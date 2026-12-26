//! End-to-end uTP peer fixture. No trackers, DHT, incoming listener or mapping.
use anyhow::{ensure, Context, Result};
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, HandshakeStats, Session, SessionOptions,
};
use librqbit_utp::{SocketOpts, UtpSocketUdp, UtpStream};
use sha1w::{ISha1, Sha1};
use std::{net::Ipv4Addr, num::NonZeroUsize, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    time::timeout,
};

fn digest(bytes: &[u8]) -> [u8; 20] {
    let mut hash = Sha1::new();
    hash.update(bytes);
    hash.finish()
}

async fn handshake(peer: &mut UtpStream, hash: [u8; 20], metadata: bool) -> Result<()> {
    ensure!(peer.remote_addr().ip().is_loopback());
    let mut hello = [0; 68];
    peer.read_exact(&mut hello).await?;
    ensure!(&hello[..20] == b"\x13BitTorrent protocol" && hello[28..48] == hash);
    hello[20..28].fill(0);
    hello[25] = if metadata { 0x10 } else { 0 };
    hello[48..].fill(88);
    peer.write_all(&hello).await?;
    Ok(())
}

async fn request(peer: &mut UtpStream, prefix: &[u8]) -> Result<Vec<u8>> {
    loop {
        let size = peer.read_u32().await? as usize;
        ensure!(size <= 4096);
        let mut frame = vec![0; size];
        peer.read_exact(&mut frame).await?;
        if frame.starts_with(prefix) {
            return Ok(frame);
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn utp_only_metadata_and_verified_piece() -> Result<()> {
    timeout(Duration::from_secs(12), async {
        let cache = tempfile::tempdir()?;
        let stats = Arc::new(HandshakeStats::default());
        let client = Session::new_with_opts(
            cache.path().into(),
            SessionOptions {
                disable_dht: true,
                disable_dht_persistence: true,
                listen_loopback_only: true,
                handshake_stats: stats.clone(),
                peer_allowed: Some(|ip| ip.is_loopback()),
                ..Default::default()
            },
        )
        .await?;
        let settings = SocketOpts {
            max_live_vsocks: NonZeroUsize::new(4),
            ..Default::default()
        };
        let _stop = settings.cancellation_token.clone().drop_guard();
        let server =
            UtpSocketUdp::new_udp_with_opts((Ipv4Addr::LOCALHOST, 0).into(), settings).await?;
        let opts = |list_only| AddTorrentOptions {
            initial_peers: Some(vec![server.bind_addr()]),
            disable_trackers: true,
            list_only,
            ..Default::default()
        };
        let payload = [67u8; 16384];
        let info = [
            b"d6:lengthi16384e4:name5:x.bin12:piece lengthi16384e6:pieces20:".as_slice(),
            &digest(&payload),
            b"e",
        ]
        .concat();
        let hash = digest(&info);
        let hash_text: String = hash.iter().map(|b| format!("{b:02x}")).collect();
        let input = AddTorrent::from_url(format!("magnet:?xt=urn:btih:{hash_text}"));
        let serve_info = async {
            let mut peer = server.accept().await?;
            handshake(&mut peer, hash, true).await?;
            let hello = format!(
                "\x14\0d1:md11:ut_metadatai3ee13:metadata_sizei{}ee",
                info.len()
            );
            peer.write_u32(hello.len().try_into()?).await?;
            peer.write_all(hello.as_bytes()).await?;
            request(&mut peer, &[20, 3]).await?;
            let mut msg = format!(
                "\x14\x03d8:msg_typei1e5:piecei0e10:total_sizei{}ee",
                info.len()
            )
            .into_bytes();
            msg.extend(&info);
            peer.write_u32(msg.len().try_into()?).await?;
            peer.write_all(&msg).await?;
            Ok::<_, anyhow::Error>(peer)
        };
        let (result, metadata_peer) =
            tokio::try_join!(client.add_torrent(input, Some(opts(true))), serve_info)?;
        let AddTorrentResponse::ListOnly(metadata) = result else {
            anyhow::bail!("expected metadata without starting a download");
        };
        assert_eq!(metadata.info_hash.0, hash);
        assert_eq!(stats.metadata().utp_connections, 1);
        assert_eq!(stats.metadata().tcp_connections, 0);
        assert_eq!(stats.metadata().handshakes, 1);
        let torrent = metadata.torrent_bytes;
        let handle = client
            .add_torrent(AddTorrent::from_bytes(torrent), Some(opts(false)))
            .await?
            .into_handle()
            .context("missing handle")?;
        handle.wait_until_initialized().await?;
        let mut stream = handle.clone().stream(0)?;
        let serve_piece = async {
            let mut peer = server.accept().await?;
            ensure!(peer.remote_addr() == metadata_peer.remote_addr());
            handshake(&mut peer, hash, false).await?;
            peer.write_all(&[0, 0, 0, 2, 5, 128, 0, 0, 0, 1, 1]).await?;
            let req = request(&mut peer, &[6]).await?;
            ensure!(req.len() == 13 && req[1..9] == [0; 8] && req[9..] == 16384u32.to_be_bytes());
            peer.write_u32(16384 + 9).await?;
            peer.write_all(&[7, 0, 0, 0, 0, 0, 0, 0, 0]).await?;
            peer.write_all(&payload).await?;
            Ok::<_, anyhow::Error>(peer)
        };
        let mut readback = vec![0; payload.len()];
        let (_, _video_peer) = tokio::try_join!(
            async {
                stream.read_exact(&mut readback).await?;
                Ok::<_, anyhow::Error>(())
            },
            serve_piece
        )?;
        assert_eq!(&readback, &payload);
        assert_eq!(stats.video().utp_connections, 1);
        assert_eq!(stats.video().tcp_connections, 0);
        assert_eq!(stats.video().handshakes, 1);
        client.cancellation_token().cancel();
        Ok(())
    })
    .await?
}
