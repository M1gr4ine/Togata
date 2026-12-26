//! Offline, synthetic peer tests for the public Togata extensions.
use anyhow::{ensure, Context, Result};
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, HandshakeStats, ManagedTorrent, PeerIo,
    PeerQuota, PeerQuotaExceeded, Session, SessionOptions,
};
use sha1w::{ISha1, Sha1};
use std::{io, net::SocketAddr, sync::Arc, time::Duration};
use tempfile::TempDir;
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};

const PIECE: usize = 16 * 1024;
const DEADLINE: Duration = Duration::from_secs(8);

fn is_limit(e: &io::Error) -> bool {
    e.get_ref().is_some_and(|cause| cause.is::<PeerQuotaExceeded>())
}

#[tokio::test]
async fn production_limit_clips_the_last_read_and_playback_has_no_cap() -> Result<()> {
    let limit = 64u64 << 20;
    let q = Arc::new(PeerQuota::new(limit));
    let mut buf = vec![0; 65537];
    let mut eof = PeerIo::new(tokio::io::empty(), Some(q.clone()));
    assert_eq!(eof.read(&mut buf).await?, 0);
    assert_eq!(q.received(), 0);
    let mut probe = PeerIo::new(tokio::io::repeat(7), Some(q.clone()));
    let mut total = 0u64;
    while total < limit {
        let n = probe.read(&mut buf).await?;
        assert_eq!(n as u64, (limit - total).min(buf.len() as u64));
        total += n as u64;
    }
    assert_eq!(q.received(), limit);
    assert!(is_limit(&probe.read_u8().await.unwrap_err()));
    let mut playback = PeerIo::new(tokio::io::repeat(7).take(limit + 1), None);
    assert_eq!(tokio::io::copy(&mut playback, &mut tokio::io::sink()).await?, limit + 1);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn simultaneous_reads_never_overdraw_or_reserve_while_pending() -> Result<()> {
    let limit = 128 * 1024 + 19;
    let q = Arc::new(PeerQuota::new(limit));
    let (idle, _other) = tokio::io::duplex(1);
    let mut idle = PeerIo::new(idle, Some(q.clone()));
    idle.write_u8(1).await?;
    let (mut rx, mut tx) = tokio::io::split(idle);
    let blocked = tokio::spawn(async move {
        tokio::join!(rx.read_u8(), tx.write_u8(2))
    });
    let mut readers = Vec::new();
    let start = Arc::new(tokio::sync::Barrier::new(12));
    for _ in 0..12 {
        let start = start.clone();
        let quota = q.clone();
        readers.push(tokio::spawn(async move {
            let bytes = vec![5; 32 * 1024];
            let mut source = PeerIo::new(bytes.as_slice(), Some(quota));
            start.wait().await;
            let mut data = Vec::new();
            if let Err(err) = source.read_to_end(&mut data).await {
                assert!(is_limit(&err));
            }
            assert!(data.iter().all(|&v| v == 5));
            data.len() as u64
        }));
    }
    timeout(DEADLINE, q.wait_exhausted()).await?;
    let mut total = 0;
    for task in readers {
        total += task.await?;
    }
    let (read, write) = timeout(DEADLINE, blocked).await??;
    assert!(is_limit(&read.unwrap_err()) && is_limit(&write.unwrap_err()));
    assert_eq!(total, limit);
    assert_eq!(q.received(), limit);
    assert_eq!(q.sent(), 1);
    let zero = Arc::new(PeerQuota::new(0));
    timeout(DEADLINE, zero.wait_exhausted()).await?;
    let mut empty = PeerIo::new(&b"x"[..], Some(zero));
    assert_eq!(empty.read(&mut []).await?, 0);
    assert!(is_limit(&empty.read_u8().await.unwrap_err()));
    Ok(())
}

fn digest(bytes: &[u8]) -> [u8; 20] {
    let mut hash = Sha1::new();
    hash.update(bytes);
    hash.finish()
}

fn info() -> Vec<u8> {
    let mut info = b"d6:lengthi65536e4:name5:x.bin12:piece lengthi16384e6:pieces80:".to_vec();
    for byte in 1..=4 {
        info.extend(digest(&[byte; PIECE]));
    }
    info.push(b'e');
    info
}

async fn session(
    cache: &TempDir,
    quota: Option<Arc<PeerQuota>>,
    stats: Arc<HandshakeStats>,
    listen: bool,
) -> Result<Arc<Session>> {
    Session::new_with_opts(
        cache.path().into(),
        SessionOptions {
            disable_dht: true,
            disable_dht_persistence: true,
            listen_port_range: listen.then_some(0..1),
            listen_loopback_only: true,
            peer_quota: quota,
            handshake_stats: stats,
            ..Default::default()
        },
    )
    .await
}

async fn listen() -> Result<TcpListener> {
    Ok(TcpListener::bind(("127.0.0.1", 0)).await?)
}

fn options(peers: &[SocketAddr]) -> AddTorrentOptions {
    AddTorrentOptions {
        initial_peers: Some(peers.to_vec()),
        disable_trackers: true,
        ..Default::default()
    }
}

async fn metadata(client: &Arc<Session>, peer: SocketAddr) -> Result<AddTorrentResponse> {
    let hash: String = digest(&info()).iter().map(|b| format!("{b:02x}")).collect();
    let mut opts = options(&[peer]);
    opts.list_only = true;
    client
        .add_torrent(
            AddTorrent::from_url(format!("magnet:?xt=urn:btih:{hash}")),
            Some(opts),
        )
        .await
}

async fn video(client: &Arc<Session>, peers: &[SocketAddr]) -> Result<Arc<ManagedTorrent>> {
    let torrent = [b"d4:info".as_slice(), &info(), b"e"].concat();
    let handle = client
        .add_torrent(AddTorrent::from_bytes(torrent), Some(options(peers)))
        .await?
        .into_handle()
        .context("no torrent handle")?;
    handle.wait_until_initialized().await?;
    Ok(handle)
}

async fn accept(l: &TcpListener) -> Result<(TcpStream, [u8; 68])> {
    accept_info(l, &info()).await
}

async fn accept_info(l: &TcpListener, info: &[u8]) -> Result<(TcpStream, [u8; 68])> {
    let (mut socket, addr) = l.accept().await?;
    ensure!(addr.ip().is_loopback());
    socket.set_nodelay(true)?;
    let mut frame = [0; 68];
    socket.read_exact(&mut frame).await?;
    ensure!(&frame[..20] == b"\x13BitTorrent protocol");
    ensure!(frame[28..48] == digest(info));
    frame[20..28].fill(0);
    frame[48..].fill(88);
    Ok((socket, frame))
}

async fn offer(l: &TcpListener, bitfield: u8) -> Result<TcpStream> {
    offer_info(l, bitfield, &info()).await
}

async fn offer_info(l: &TcpListener, bitfield: u8, info: &[u8]) -> Result<TcpStream> {
    let (mut socket, frame) = accept_info(l, info).await?;
    let mut bytes = frame.to_vec();
    bytes.extend([0, 0, 0, 2, 5, bitfield, 0, 0, 0, 1, 1]);
    socket.write_all(&bytes).await?;
    Ok(socket)
}

async fn message(socket: &mut TcpStream, kind: u8) -> Result<Vec<u8>> {
    loop {
        let len = socket.read_u32().await? as usize;
        ensure!(len <= 4096);
        let mut msg = vec![0; len];
        socket.read_exact(&mut msg).await?;
        if msg.first() == Some(&kind) {
            return Ok(msg);
        }
    }
}

async fn request(socket: &mut TcpStream) -> Result<u32> {
    let msg = message(socket, 6).await?;
    ensure!(msg.len() == 13 && msg[5..9] == [0; 4] && msg[9..] == 16384u32.to_be_bytes());
    Ok(u32::from_be_bytes(msg[1..5].try_into()?))
}

async fn piece(socket: &mut TcpStream, index: u32, byte: u8) -> Result<()> {
    block(socket, index, 0, byte).await
}

async fn block(socket: &mut TcpStream, index: u32, begin: u32, byte: u8) -> Result<()> {
    let mut msg = (16384u32 + 9).to_be_bytes().to_vec();
    msg.push(7);
    msg.extend(index.to_be_bytes());
    msg.extend(begin.to_be_bytes());
    msg.extend([byte; PIECE]);
    socket.write_all(&msg).await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn shared_probe_counts_metadata_restart_external_stream_and_partial_piece() -> Result<()> {
    timeout(DEADLINE, async {
        let info = info();
        let hello = format!("\x14\0d1:md11:ut_metadatai3ee13:metadata_sizei{}ee", info.len());
        let mut data = format!(
            "\x14\x03d8:msg_typei1e5:piecei0e10:total_sizei{}ee",
            info.len()
        ).into_bytes();
        data.extend(info);
        let meta_bytes = (68 + 4 + hello.len() + 4 + data.len()) as u64;
        let limit = meta_bytes + 7 + 68 + 11 + 13 + 8192;
        let q = Arc::new(PeerQuota::new(limit));
        let stats = Arc::new(HandshakeStats::default());
        let cache = tempfile::tempdir()?;
        let l = listen().await?;
        let first = session(&cache, Some(q.clone()), stats.clone(), false).await?;
        let server = async {
            let (mut socket, mut frame) = accept(&l).await?;
            frame[25] = 0x10;
            socket.write_all(&frame).await?;
            socket.write_u32(hello.len().try_into()?).await?;
            socket.write_all(hello.as_bytes()).await?;
            loop {
                let msg = message(&mut socket, 20).await?;
                if msg.get(1) == Some(&3) {
                    break;
                }
            }
            socket.write_u32(data.len().try_into()?).await?;
            socket.write_all(&data).await?;
            Ok::<_, anyhow::Error>(socket)
        };
        let (result, _meta_peer) = tokio::try_join!(metadata(&first, l.local_addr()?), server)?;
        ensure!(matches!(result, AddTorrentResponse::ListOnly(_)));
        assert_eq!(q.received(), meta_bytes);
        assert_eq!(stats.metadata().handshakes, 1);
        first.cancellation_token().cancel();
        drop(first);

        let mut external = PeerIo::new(&b"outside"[..], Some(q.clone()));
        assert_eq!(external.read(&mut [0; 16]).await?, 7);
        let next = session(&cache, Some(q.clone()), stats.clone(), false).await?;
        let handle = video(&next, &[l.local_addr()?]).await?;
        let mut stream = handle.clone().stream(0)?;
        let mut peer = offer(&l, 0xf0).await?;
        assert_eq!(request(&mut peer).await?, 0);
        let mut buf = [0; 64];
        let (read, sent) = tokio::join!(stream.read(&mut buf), piece(&mut peer, 0, 1));
        sent?;
        assert!(is_limit(&read.unwrap_err()));
        assert_eq!(buf, [0; 64]);
        next.cancellation_token().cancelled().await;
        assert!(q.exhausted());
        assert_eq!(q.received(), limit);
        assert!(q.sent() > 2 * 68);
        assert_eq!(stats.video().handshakes, 1);
        assert_eq!(handle.stats().progress_bytes, 0);
        assert!(handle.wait_until_completed().await.unwrap_err().is::<PeerQuotaExceeded>());
        assert!(handle.wait_until_initialized().await.unwrap_err().is::<PeerQuotaExceeded>());
        let err = session(&cache, Some(q), stats, false).await.err().context("reused limit")?;
        ensure!(err.is::<PeerQuotaExceeded>());
        Ok(())
    }).await?
}

#[tokio::test]
async fn quota_during_plain_or_mse_is_not_a_remote_disconnect() -> Result<()> {
    for negotiate in [false, true] {
        timeout(DEADLINE, async {
            let cache = tempfile::tempdir()?;
            let q = Arc::new(PeerQuota::new(37));
            let stats = Arc::new(HandshakeStats::default());
            let client = session(&cache, Some(q.clone()), stats.clone(), false).await?;
            let l = listen().await?;
            let server = async {
                let (mut socket, frame) = accept(&l).await?;
                if negotiate {
                    socket.shutdown().await?;
                    socket = l.accept().await?.0;
                    socket.read_exact(&mut [0; 96]).await?;
                }
                socket.write_all(&frame).await?;
                Ok::<_, anyhow::Error>(socket)
            };
            let (result, peer) = tokio::join!(metadata(&client, l.local_addr()?), server);
            let _peer = peer?;
            ensure!(result.err().context("metadata succeeded")?.is::<PeerQuotaExceeded>());
            client.cancellation_token().cancelled().await;
            let counts = stats.metadata();
            assert_eq!(counts.negotiation_attempts, u64::from(negotiate));
            assert_eq!(counts.handshake_eof, u64::from(negotiate));
            assert_eq!(counts.handshake_partial + counts.handshake_rejected, 0);
            assert_eq!(q.received(), 37);
            assert_eq!(q.sent(), 68 + 96 * u64::from(negotiate));
            Ok::<_, anyhow::Error>(())
        }).await??;
    }
    Ok(())
}

#[tokio::test]
async fn incoming_handshake_is_capped_before_parsing() -> Result<()> {
    timeout(DEADLINE, async {
        let cache = tempfile::tempdir()?;
        let q = Arc::new(PeerQuota::new(9));
        let client = session(&cache, Some(q.clone()), Default::default(), true).await?;
        let mut socket = TcpStream::connect(("127.0.0.1", client.tcp_listen_port().unwrap())).await?;
        socket.write_all(b"\x13BitTorrent protocol").await?;
        client.cancellation_token().cancelled().await;
        assert_eq!(q.received(), 9);
        Ok(())
    }).await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stalled_head_moves_once_and_other_peers_keep_working() -> Result<()> {
    timeout(DEADLINE, async {
        let cache = tempfile::tempdir()?;
        let client = session(&cache, None, Default::default(), false).await?;
        let (slow, fast, side) = (listen().await?, listen().await?, listen().await?);
        let torrent = video(&client, &[slow.local_addr()?, fast.local_addr()?, side.local_addr()?]).await?;
        let mut stream = torrent.clone().stream(0)?;
        let mut slow = offer(&slow, 0x80).await?;
        assert_eq!(request(&mut slow).await?, 0);
        let mut side = offer(&side, 0x40).await?;
        assert_eq!(request(&mut side).await?, 1);
        piece(&mut side, 1, 2).await?;
        let mut fast = offer(&fast, 0x80).await?;

        // The head is reserved, not verified. A different peer can deliver
        // the next piece without having the missing head or stealing it.
        let mut bytes = [77; 32];
        while torrent.read_verified_at(0, PIECE as u64, &mut bytes).is_err() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(bytes, [2; 32]);
        ensure!(torrent.read_verified_at(0, 0, &mut bytes).is_err());
        assert_eq!(bytes, [2; 32]);
        assert_eq!(stream.position(), 0);
        assert!(timeout(Duration::from_millis(100), stream.read_u8()).await.is_err());
        assert_eq!(timeout(Duration::from_secs(3), request(&mut fast)).await??, 0);
        let cancel = message(&mut slow, 8).await?;
        assert_eq!(&cancel[1..5], &[0; 4]);
        // A late reply to CANCEL must not overwrite the new owner's data.
        piece(&mut slow, 0, 99).await?;
        // Wait longer than the stall threshold. No handoff back to the old
        // peer, even when neither owner has speed history for this torrent.
        assert!(timeout(Duration::from_millis(1700), request(&mut slow)).await.is_err());
        ensure!(torrent.read_verified_at(0, 0, &mut bytes).is_err());
        drop(slow);
        piece(&mut fast, 0, 1).await?;
        assert_eq!(stream.read_u8().await?, 1);
        assert_eq!(torrent.read_verified_at(0, (PIECE - 3) as u64, &mut bytes)?, 3);
        assert_eq!(bytes[..3], [1; 3]);
        assert_eq!(bytes[3..], [2; 29]);
        assert_eq!(stream.position(), 1);
        assert_eq!(torrent.stats().progress_bytes, (2 * PIECE) as u64);
        client.cancellation_token().cancel();
        Ok(())
    }).await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn late_have_wakes_idle_peer_and_bad_head_never_reaches_reader() -> Result<()> {
    timeout(DEADLINE, async {
        let cache = tempfile::tempdir()?;
        let client = session(&cache, None, Default::default(), false).await?;
        let (bad, late) = (listen().await?, listen().await?);
        let torrent = video(&client, &[bad.local_addr()?, late.local_addr()?]).await?;
        let mut stream = torrent.clone().stream(0)?;
        let mut bad = offer(&bad, 0x80).await?;
        assert_eq!(request(&mut bad).await?, 0);
        piece(&mut bad, 0, 42).await?;
        // The client drops the peer on checksum failure.
        let mut ignored = Vec::new();
        let _ = bad.read_to_end(&mut ignored).await;
        assert!(timeout(Duration::from_millis(100), stream.read_u8()).await.is_err());
        let mut buf = [9; 32];
        ensure!(torrent.read_verified_at(0, 0, &mut buf).is_err());
        assert_eq!(buf, [9; 32]);
        let mut late = offer(&late, 0x10).await?;
        assert_eq!(request(&mut late).await?, 3);
        piece(&mut late, 3, 4).await?;
        while torrent.read_verified_at(0, (PIECE * 3) as u64, &mut buf).is_err() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        late.write_all(&[0, 0, 0, 5, 4, 0, 0, 0, 0]).await?;
        assert_eq!(timeout(Duration::from_secs(1), request(&mut late)).await??, 0);
        piece(&mut late, 0, 1).await?;
        assert_eq!(stream.read_u8().await?, 1);
        assert_eq!(torrent.stats().progress_bytes, (2 * PIECE) as u64);
        client.cancellation_token().cancel();
        Ok(())
    }).await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn seek_replaces_head_priority_and_disconnect_releases_reservation() -> Result<()> {
    timeout(DEADLINE, async {
        let cache = tempfile::tempdir()?;
        let client = session(&cache, None, Default::default(), false).await?;
        let (old, next) = (listen().await?, listen().await?);
        let torrent = video(&client, &[old.local_addr()?, next.local_addr()?]).await?;
        let mut stream = torrent.clone().stream(0)?;
        let mut old = offer(&old, 0x20).await?;
        assert_eq!(request(&mut old).await?, 2);
        stream.seek(io::SeekFrom::Start((2 * PIECE + 13) as u64)).await?;
        drop(old);
        // Wait for removal, not a fixed delay before a race with that peer.
        while torrent.stats().live.context("not live")?.snapshot.peer_stats.live != 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let mut next = offer(&next, 0xf0).await?;
        assert_eq!(request(&mut next).await?, 2);
        piece(&mut next, 2, 3).await?;
        assert_eq!(stream.read_u8().await?, 3);
        let pos = stream.position();
        let mut buf = [0; 32];
        ensure!(torrent.read_verified_at(0, 0, &mut buf).is_err());
        assert_eq!(torrent.read_verified_at(0, (2 * PIECE + 1) as u64, &mut buf)?, 32);
        assert_eq!(stream.position(), pos);
        for _ in 0..3 {
            let id = request(&mut next).await?;
            ensure!(id < 4 && id != 2);
            piece(&mut next, id, u8::try_from(id + 1)?).await?;
        }
        stream.seek(io::SeekFrom::Start(0)).await?;
        let mut data = Vec::new();
        stream.read_to_end(&mut data).await?;
        assert_eq!(data.len(), 4 * PIECE);
        for (index, part) in data.chunks_exact(PIECE).enumerate() {
            ensure!(part.iter().all(|&b| usize::from(b) == index + 1));
        }
        client.cancellation_token().cancel();
        Ok(())
    }).await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn verified_reads_use_file_relative_offsets_and_never_start_a_paused_torrent() -> Result<()> {
    timeout(DEADLINE, async {
        let cache = tempfile::tempdir()?;
        let client = session(&cache, None, Default::default(), false).await?;
        // b.bin starts seven bytes into piece 1. Piece 2 is corrupt on disk.
        let mut bytes = Vec::new();
        for v in 1..=4 {
            bytes.extend([v; PIECE]);
        }
        let mut torrent = b"d4:infod5:filesld6:lengthi16391e4:pathl5:a.bineed6:lengthi49145e4:pathl5:b.bineee4:name4:test12:piece lengthi16384e6:pieces80:".to_vec();
        for part in bytes.chunks_exact(PIECE) {
            torrent.extend(digest(part));
        }
        torrent.extend(b"ee");
        bytes[2 * PIECE] ^= 1;
        std::fs::write(cache.path().join("a.bin"), &bytes[..PIECE + 7])?;
        std::fs::write(cache.path().join("b.bin"), &bytes[PIECE + 7..])?;
        let mut opts = options(&[]);
        opts.paused = true;
        opts.overwrite = true;
        opts.output_folder = Some(cache.path().to_string_lossy().into_owned());
        let handle = client.add_torrent(AddTorrent::from_bytes(torrent), Some(opts))
            .await?.into_handle().context("no handle")?;
        handle.wait_until_initialized().await?;
        ensure!(handle.is_paused());
        let mut dst = [8; 32];
        assert_eq!(handle.read_verified_at(1, 0, &mut dst)?, 32);
        assert_eq!(dst, [2; 32]);
        assert_eq!(handle.read_verified_at(1, (PIECE - 10) as u64, &mut dst)?, 3);
        ensure!(handle.read_verified_at(1, (PIECE - 7) as u64, &mut dst).is_err());
        assert_eq!(dst, [2; 32]);
        assert_eq!(handle.read_verified_at(1, 49142, &mut dst)?, 3);
        assert_eq!(dst[..3], [4; 3]);
        assert_eq!(dst[3..], [2; 29]);
        assert_eq!(handle.read_verified_at(0, 16390, &mut dst)?, 1);
        ensure!(handle.read_verified_at(0, 16391, &mut dst).is_err());
        ensure!(handle.read_verified_at(1, u64::MAX, &mut dst).is_err());
        ensure!(handle.read_verified_at(2, 0, &mut dst).is_err());
        ensure!(handle.is_paused() && handle.live().is_none());
        client.cancellation_token().cancel();
        Ok(())
    }).await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cancelling_a_full_window_returns_capacity_and_keeps_partial_data_private() -> Result<()> {
    timeout(Duration::from_secs(15), async {
        let cache = tempfile::tempdir()?;
        let client = session(&cache, None, Default::default(), false).await?;
        let (old, fresh) = (listen().await?, listen().await?);
        let mut info = b"d6:lengthi4194304e4:name5:x.bin12:piece lengthi2097152e6:pieces40:".to_vec();
        info.extend(digest(&vec![1; 128 * PIECE]));
        info.extend(digest(&vec![2; 128 * PIECE]));
        info.push(b'e');
        let torrent = [b"d4:info".as_slice(), &info, b"e"].concat();
        let opts = options(&[old.local_addr()?, fresh.local_addr()?]);
        let handle = client.add_torrent(AddTorrent::from_bytes(torrent), Some(opts))
            .await?.into_handle().context("no handle")?;
        handle.wait_until_initialized().await?;
        let mut stream = handle.clone().stream(0)?;
        let mut old = offer_info(&old, 0xc0, &info).await?;
        for n in 0..128u32 {
            let msg = message(&mut old, 6).await?;
            ensure!(msg.len() == 13 && msg[1..5] == [0; 4]);
            assert_eq!(msg[5..9], (n * 16384).to_be_bytes());
        }
        let mut fresh = offer_info(&fresh, 0x80, &info).await?;
        assert_eq!(request(&mut fresh).await?, 0);
        // The old peer honors all CANCEL frames (no replies) and can
        // immediately use its released window to start the second piece.
        assert_eq!(timeout(Duration::from_secs(2), request(&mut old)).await??, 1);
        block(&mut fresh, 0, 0, 1).await?;
        while handle.stats().live.context("not live")?.snapshot.fetched_bytes == 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let mut buf = [7; 64];
        assert!(handle.read_verified_at(0, 0, &mut buf).is_err());
        assert_eq!(buf, [7; 64]);
        assert!(timeout(Duration::from_millis(50), stream.read_u8()).await.is_err());
        for n in 1..128u32 {
            let msg = message(&mut fresh, 6).await?;
            ensure!(msg.len() == 13 && msg[1..5] == [0; 4]);
            assert_eq!(msg[5..9], (n * 16384).to_be_bytes());
            block(&mut fresh, 0, n * 16384, 1).await?;
        }
        assert_eq!(stream.read_u8().await?, 1);
        assert_eq!(handle.read_verified_at(0, 0, &mut buf)?, 64);
        assert_eq!(buf, [1; 64]);
        assert_eq!(stream.position(), 1);
        client.cancellation_token().cancel();
        Ok(())
    }).await?
}
