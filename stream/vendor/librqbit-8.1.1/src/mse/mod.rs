//! Togata: outbound BitTorrent MSE/PE. The caller owns the common deadline,
//! cancellation, and validation of the returned BT handshake. The negotiation
//! does not authenticate the peer or replace torrent integrity checks.
mod crypto;

use crate::handshake::{read_error, Failure};
use anyhow::{Context, Result};
use crypto::{Cipher, Exchange};
use sha1w::{ISha1, Sha1};
use std::{
    io,
    pin::Pin,
    task::{Context as PollContext, Poll},
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader, ReadBuf};
use zeroize::Zeroizing;

const HEADER: u32 = 1;
const FULL: u32 = 2;
const MAX_PADDING: usize = 512;

pub type Reader = Box<dyn AsyncRead + Send + Unpin>;
pub type Writer = Box<dyn AsyncWrite + Send + Unpin>;

struct PeerReader {
    stream: BufReader<Reader>,
    cipher: Cipher,
}

impl AsyncRead for PeerReader {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut PollContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let start = buf.filled().len();
        std::task::ready!(Pin::new(&mut self.stream).poll_read(cx, buf))?;
        self.cipher.apply(&mut buf.filled_mut()[start..]);
        Poll::Ready(Ok(()))
    }
}

pub struct PeerWriter<W> {
    stream: W,
    cipher: Option<Cipher>,
}

impl<W: AsyncWrite + Unpin> PeerWriter<W> {
    pub fn plain(stream: W) -> Self {
        Self { stream, cipher: None }
    }

    // The peer loop serializes a fresh message before every call, and drops
    // the connection on write failure or cancellation. Transform it only once,
    // even when the underlying socket requires multiple partial writes.
    pub async fn send(&mut self, message: &mut [u8]) -> io::Result<()> {
        if let Some(cipher) = &mut self.cipher {
            cipher.apply(message);
        }
        self.stream.write_all(message).await
    }
}

fn digest(parts: &[&[u8]]) -> [u8; 20] {
    let mut hash = Sha1::new();
    for part in parts {
        hash.update(part);
    }
    hash.finish()
}

async fn receive(stream: &mut BufReader<Reader>, bytes: &mut [u8], prior: usize) -> Result<()> {
    let mut filled = 0;
    while filled < bytes.len() {
        let n = stream.read(&mut bytes[filled..]).await
            .map_err(|e| read_error(e, prior + filled))?;
        if n == 0 {
            return Err(Failure::disconnected(prior + filled).into());
        }
        filled += n;
    }
    Ok(())
}

pub async fn negotiate(
    read: Reader,
    mut write: Writer,
    info_hash: &[u8; 20],
    handshake: &[u8],
) -> Result<(Reader, PeerWriter<Writer>)> {
    let mut read = BufReader::with_capacity(1024, read);
    let mut public = [0; 96];
    let exchange = Exchange::start(&mut public).context("MSE initialization failed")?;
    write.write_all(&public).await?; // Empty PadA.
    let mut peer = [0; 96];
    receive(&mut read, &mut peer, 0).await?;
    let mut shared = Zeroizing::new([0; 96]);
    if !exchange.finish(&peer, &mut shared) {
        return Err(Failure::Rejected.into());
    }

    let mut send = Cipher::new(&Zeroizing::new(digest(&[b"keyA", &shared[..], info_hash])))
        .context("MSE writer initialization failed")?;
    let mut recv = Cipher::new(&Zeroizing::new(digest(&[b"keyB", &shared[..], info_hash])))
        .context("MSE reader initialization failed")?;
    let mut request = Vec::with_capacity(56 + handshake.len());
    request.extend(digest(&[b"req1", &shared[..]]));
    let req2 = digest(&[b"req2", info_hash]);
    let req3 = digest(&[b"req3", &shared[..]]);
    request.extend(req2.iter().zip(req3).map(|(a, b)| a ^ b));
    drop(shared);

    // Encrypted VC, supported modes, empty PadC, and the initial payload.
    // Sending the BT handshake as IA avoids deadlocking on a responder that
    // waits for it before selecting a mode. Never send the same frame twice.
    request.extend([0; 8]);
    request.extend((HEADER | FULL).to_be_bytes());
    request.extend(0u16.to_be_bytes());
    request.extend(u16::try_from(handshake.len())?.to_be_bytes());
    request.extend(handshake);
    send.apply(&mut request[40..]);
    write.write_all(&request).await?;

    // Find the encrypted verification constant after 0..=512 bytes of PadB.
    // Only consume the marker. The buffered tail may contain several messages.
    let mut vc = [0; 8];
    recv.apply(&mut vc);
    let mut window = [0; 8];
    receive(&mut read, &mut window, 96).await?;
    for _ in 0..MAX_PADDING {
        if window == vc {
            break;
        }
        window.copy_within(1.., 0);
        receive(&mut read, &mut window[7..], 96).await?;
    }
    if window != vc {
        return Err(Failure::Rejected.into());
    }
    let mut response = [0; 6];
    receive(&mut read, &mut response, 96).await?;
    recv.apply(&mut response);
    let mode = u32::from_be_bytes(response[..4].try_into().unwrap());
    let padding = u16::from_be_bytes([response[4], response[5]]) as usize;
    if !matches!(mode, HEADER | FULL) || padding > MAX_PADDING {
        return Err(Failure::Rejected.into());
    }
    let mut pad = [0; MAX_PADDING];
    receive(&mut read, &mut pad[..padding], 96).await?;
    recv.apply(&mut pad[..padding]);
    if mode == HEADER {
        Ok((Box::new(read), PeerWriter::plain(write)))
    } else {
        Ok((
            Box::new(PeerReader { stream: read, cipher: recv }),
            PeerWriter { stream: write, cipher: Some(send) },
        ))
    }
}
