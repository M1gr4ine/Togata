use std::time::Duration;

use crate::{
    handshake::{read_error, Failure},
    peer_connection::{holepunch, with_timeout},
};
use anyhow::Context;
use buffers::ByteBuf;
use peer_binary_protocol::{
    Handshake, MessageBorrowed, MessageDeserializeError, PIECE_MESSAGE_DEFAULT_LEN,
};
use tokio::io::AsyncReadExt;

pub struct ReadBuf {
    buf: Vec<u8>,
    // How many bytes into the buffer we have read from the connection.
    // New reads should go past this.
    filled: usize,
    // How many bytes have we successfully deserialized.
    processed: usize,
}

impl ReadBuf {
    pub fn new() -> Self {
        Self {
            buf: vec![0; PIECE_MESSAGE_DEFAULT_LEN * 2],
            filled: 0,
            processed: 0,
        }
    }

    fn prepare_for_read(&mut self, need_additional_bytes: usize) {
        // Ensure the buffer starts from the to-be-deserialized message.
        if self.processed > 0 {
            if self.filled > self.processed {
                self.buf.copy_within(self.processed..self.filled, 0);
            }
            self.filled -= self.processed;
            self.processed = 0;
        }

        // Ensure we have enough capacity to deserialize the message.
        if self.buf.len() < self.filled + need_additional_bytes {
            self.buf.reserve(need_additional_bytes);
            self.buf.resize(self.buf.capacity(), 0);
        }
    }

    // Togata: the caller times the whole handshake, never each individual
    // read. Preserve bytes beyond the frame for the next read_message.
    pub async fn read_handshake(
        &mut self,
        mut conn: impl AsyncReadExt + Unpin,
    ) -> anyhow::Result<Handshake<ByteBuf<'_>>> {
        const PREFIX: &[u8] = b"\x13BitTorrent protocol";
        const FRAME_LEN: usize = 1 + 19 + 8 + 20 + 20;
        while self.filled < FRAME_LEN {
            let n = conn.read(&mut self.buf[self.filled..]).await
                .map_err(|e| read_error(e, self.filled))?;
            if n == 0 {
                return Err(Failure::disconnected(self.filled).into());
            }
            self.filled += n;
            if !PREFIX.starts_with(&self.buf[..self.filled.min(PREFIX.len())]) {
                return Err(Failure::Rejected.into());
            }
        }
        let (h, size) = Handshake::deserialize(&self.buf[..self.filled])
            .map_err(|_| Failure::Rejected)?;
        self.processed = size;
        Ok(h)
    }

    // Read a message into the buffer, try to deserialize it and call the callback on it.
    pub async fn read_message(
        &mut self,
        mut conn: impl AsyncReadExt + Unpin,
        timeout: Duration,
        on_holepunch: impl Fn(holepunch::Packet),
    ) -> anyhow::Result<MessageBorrowed<'_>> {
        loop {
            let frame = &self.buf[self.processed..self.filled];
            // Wait for the extension ID even if the header was fragmented.
            // Never grow the buffer to a peer-selected size for BEP 55.
            let len = frame.first_chunk::<4>().copied().map_or(0, u32::from_be_bytes);
            let extended = len >= 2 && frame.get(4) == Some(&holepunch::EXTENDED);
            let need_additional_bytes = if extended && frame.len() == 5 {
                1
            } else if extended && frame[5] == holepunch::LOCAL_ID {
                anyhow::ensure!(matches!(len, 10 | 14 | 22 | 26), "invalid BEP 55 length");
                let end = 4 + len as usize;
                if frame.len() >= end {
                    self.processed += end;
                    if let Some(packet) = holepunch::Packet::decode(&frame[6..end]) {
                        on_holepunch(packet);
                    }
                    continue;
                }
                end - frame.len()
            } else {
                match MessageBorrowed::deserialize(frame) {
                    Err(MessageDeserializeError::NotEnoughData(d, _)) => d,
                    Ok((msg, size)) => {
                        self.processed += size;

                        // Rust's borrow checker can't do this early return so resort to unsafe.
                        // This erases the lifetime so that it's happy.
                        let msg: MessageBorrowed<'_> =
                            unsafe { std::mem::transmute(msg as MessageBorrowed<'_>) };
                        return Ok(msg);
                    }
                    Err(e) => return Err(e.into()),
                }
            };
            self.prepare_for_read(need_additional_bytes);
            debug_assert!(!self.buf[self.filled..].is_empty());
            let size = with_timeout(timeout, conn.read(&mut self.buf[self.filled..]))
                .await
                .context("error reading from peer")?;
            if size == 0 {
                return Err(std::io::Error::from(std::io::ErrorKind::UnexpectedEof).into());
            }
            self.filled += size;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::peer_connection::holepunch::{Kind, Packet, LOCAL_ID};
    use std::cell::Cell;
    use tokio::io::AsyncWriteExt;

    #[tokio::test]
    async fn fragmented_binary_extension_preserves_the_following_frame() {
        let packet = Packet { addr: "[2001:db8::1]:6881".parse().unwrap(), kind: Kind::Connect };
        let mut bytes = Vec::new();
        packet.encode(LOCAL_ID, &mut bytes);
        bytes.extend_from_slice(&[0, 0, 0, 1, 1]); // unchoke
        let (mut tx, mut rx) = tokio::io::duplex(1);
        let seen = Cell::new(None);
        let mut buf = ReadBuf::new();
        let (written, msg) = tokio::join!(
            tx.write_all(&bytes),
            buf.read_message(&mut rx, Duration::from_secs(1), |p| seen.set(Some(p)))
        );
        written.unwrap();
        assert_eq!(seen.get(), Some(packet));
        assert!(matches!(msg.unwrap(), MessageBorrowed::Unchoke));
    }

    #[tokio::test]
    async fn oversized_extension_rejected_before_allocating_or_reading_payload() {
        let bytes = [255, 255, 255, 255, 20, LOCAL_ID];
        let mut buf = ReadBuf::new();
        let capacity = buf.buf.capacity();
        let err = buf.read_message(&bytes[..], Duration::from_secs(1), |_| panic!())
            .await.unwrap_err();
        assert!(err.to_string().contains("BEP 55"));
        assert_eq!(buf.buf.capacity(), capacity);
    }
}
