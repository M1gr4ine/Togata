use super::*;
use crate::{add_video, manifest, safety, serve_ranges, storage, tests::test_transfer, webseed};
use anyhow::{Context, Result};
use axum::{
    Router,
    http::{HeaderMap, StatusCode, header},
    routing::get,
};
use librqbit::{AddTorrentOptions, Session, SessionOptions, storage::StorageFactoryExt};
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::Notify,
    time::timeout,
};

const PIECE: usize = 64 << 10;
const PREFIX: usize = 140;
const VIDEO: usize = 6 * PIECE + 113;
const WAIT: Duration = Duration::from_secs(8);

struct Fixture {
    transfer: Arc<Transfer>,
    torrent: Arc<ManagedTorrent>,
    video: manifest::Video,
    data: Arc<Vec<u8>>,
    session: Arc<Session>,
    cache: tempfile::TempDir,
}

impl Fixture {
    async fn new(probe: bool) -> Result<Self> {
        let mut data: Vec<_> = (0..PREFIX + VIDEO + 47).map(|i| (i % 239) as u8).collect();
        data[PREFIX..PREFIX + 16].copy_from_slice(b"\0\0\0\x10ftypisom\0\0\0\0");
        let mut raw = b"d4:infod5:filesl".to_vec();
        for (file, len) in [("a.srt", PREFIX), ("film.mp4", VIDEO), ("z.jpg", 47)] {
            raw.extend(format!("d6:lengthi{len}e4:pathl{}:{file}ee", file.len()).bytes());
        }
        let hashes: Vec<_> = data.chunks(PIECE).flat_map(crate::v2::sha1).collect();
        let pieces = format!("e4:name4:pack12:piece lengthi{PIECE}e6:pieces{}:", hashes.len());
        raw.extend(pieces.bytes());
        raw.extend(hashes);
        raw.extend(b"ee");
        let mut transfer = test_transfer();
        if probe {
            Arc::get_mut(&mut transfer).unwrap().quota =
                Some(Arc::new(librqbit::PeerQuota::new(64 << 20)));
        }
        let cache = tempfile::tempdir()?;
        let safety = Arc::new(safety::MediaSafety::new()?);
        let video = manifest::validate_request(&raw, None, vec![], &safety, None)?;
        assert_eq!(video.index, 1);
        let session = Session::new_with_opts(
            cache.path().into(),
            SessionOptions {
                peer_quota: transfer.quota.clone(),
                disable_dht: true,
                disable_dht_persistence: true,
                cancellation_token: Some(transfer.stop.child_token()),
                ..Default::default()
            },
        )
        .await?;
        let store = storage::SelectedStorage {
            folder: cache.path().into(),
            video: video.index,
            name: video.name.clone(),
            safety,
            declined: transfer.scan_declined.clone(),
        };
        let torrent = add_video(
            &session,
            &video,
            AddTorrentOptions {
                only_files: Some(vec![video.index]),
                disable_trackers: true,
                storage_factory: Some(store.boxed()),
                ..Default::default()
            },
        )
        .await?;
        Ok(Self {
            transfer,
            torrent,
            video,
            data: Arc::new(data),
            session,
            cache,
        })
    }

    fn mirror(&self, url: String) {
        let seeds = webseed::from_sources(
            &self.video.torrent, "", &self.video, &[url], self.transfer.stop.clone(),
        )
        .unwrap();
        assert!(self.transfer.webseed.set(seeds).is_ok());
    }

    async fn close(&self) -> Result<()> {
        // Release the delete-on-close cache before TempDir tries to remove
        // its parent directory, including while a peer task is winding down.
        self.session.delete(self.torrent.id().into(), false).await?;
        self.transfer.stop.cancel();
        Ok(())
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.transfer.stop.cancel();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn whole_piece_validation_and_racing_writers() -> Result<()> {
    let f = Fixture::new(false).await?;
    let live = f.torrent.live().context("missing live torrent")?;
    let stop = &f.transfer.stop;
    let mut bad = f.data[..PIECE].to_vec();
    bad[0] ^= 1; // Only the preceding subtitle is wrong.
    assert!(!live.inject_webseed_piece(0, &bad, stop)?);
    assert!(!live.inject_webseed_piece(0, &f.data[PREFIX..PIECE], stop)?);
    let mut head = [0; 16];
    assert!(f.torrent.read_verified_at(1, 0, &mut head).is_err());
    assert_eq!(live.get_approx_have_bytes(), 0);
    let cancelled = stop.child_token();
    cancelled.cancel();
    let result = live.inject_webseed_piece_with(0, &f.data[..PIECE], &cancelled, |_| {
        panic!("cancelled submission was attributed to the mirror")
    });
    assert!(result.is_err());
    let mut stream = f.torrent.clone().stream(1)?;
    let accepted = Arc::new(AtomicUsize::new(0));
    let inject = || {
        let live = live.clone();
        let data = f.data.clone();
        let stop = stop.clone();
        let accepted = accepted.clone();
        tokio::task::spawn_blocking(move || {
            live.inject_webseed_piece_with(0, &data[..PIECE], &stop, |len| {
                accepted.fetch_add(len, Ordering::Relaxed);
            })
        })
    };
    let (first, second, read) = tokio::join!(
        inject(), inject(), timeout(WAIT, stream.read_exact(&mut head))
    );
    assert!(first?? && second??);
    // The subtitle prefix is verified as part of this piece, exactly once.
    assert_eq!(accepted.load(Ordering::Relaxed), PIECE);
    read??;
    assert_eq!(head, f.data[PREFIX..PREFIX + head.len()]);
    timeout(WAIT, f.transfer.prepare(&f.torrent, &f.video, f.cache.path())).await??;
    assert_eq!(f.transfer.state.lock().unwrap()["headerReady"], true);
    let last = f.data.len() / PIECE;
    let tail = &f.data[last * PIECE..];
    assert!(live.inject_webseed_piece_with(last as u32, tail, stop, |len| {
        accepted.fetch_add(len, Ordering::Relaxed);
    })?);
    assert_eq!(accepted.load(Ordering::Relaxed), PIECE + tail.len());
    let mut end = [0; 12];
    f.torrent.read_verified_at(1, (VIDEO - end.len()) as u64, &mut end)?;
    assert_eq!(end, f.data[PREFIX + VIDEO - end.len()..PREFIX + VIDEO]);
    let stats = live.stats_snapshot();
    assert_eq!(stats.downloaded_and_checked_pieces, 2);
    assert_eq!(stats.downloaded_and_checked_bytes, (PIECE + tail.len()) as u64);
    assert_eq!(live.get_approx_have_bytes(), stats.downloaded_and_checked_bytes);
    assert_eq!(stats.fetched_bytes, 0);
    f.close().await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cancelled_range_gives_way_to_seek_without_fetching_gaps() -> Result<()> {
    let f = Fixture::new(false).await?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let seed = webseed::test_source(listener.local_addr()?);
    f.mirror(format!("{}film.mp4", seed.url()));
    let waiting = Arc::new(Notify::new());
    let release = Arc::new(Notify::new());
    let stale = PIECE - PREFIX;
    let handler = {
        let waiting = waiting.clone();
        let release = release.clone();
        let data = f.data.clone();
        move |headers: HeaderMap| {
            let (waiting, release, data) = (waiting.clone(), release.clone(), data.clone());
            async move {
                let range = headers[header::RANGE].to_str().unwrap();
                let (left, right) = range.strip_prefix("bytes=").unwrap().split_once('-').unwrap();
                let (left, right) = (left.parse::<usize>().unwrap(), right.parse::<usize>().unwrap());
                if left == stale {
                    waiting.notify_one();
                    release.notified().await;
                }
                (
                    StatusCode::PARTIAL_CONTENT,
                    [(header::CONTENT_RANGE, format!("bytes {left}-{right}/{VIDEO}"))],
                    data[PREFIX + left..=PREFIX + right].to_vec(),
                )
            }
        }
    };
    let server = tokio::spawn(serve_ranges(listener, Router::new().route("/film.mp4", get(handler))));
    let body = f.transfer.begin_body();
    let old = start(&f.transfer, &f.torrent, 1, stale as u64, 1, &body);
    timeout(WAIT, waiting.notified()).await?;
    let target = 4 * PIECE - PREFIX + 7;
    let mut stream = f.torrent.clone().stream(1)?;
    stream.seek(std::io::SeekFrom::Start(target as u64)).await?;
    let next = f.transfer.begin_body();
    assert!(body.is_cancelled());
    let window = start(&f.transfer, &f.torrent, 1, target as u64, PIECE as u64, &next);
    // The old HTTP future must be dropped while its upstream still waits.
    timeout(WAIT, old.0.as_ref().unwrap().0.closed()).await?;
    let mut output = vec![0; PIECE];
    timeout(WAIT, stream.read_exact(&mut output)).await??;
    window.advance((target + output.len()) as u64);
    assert_eq!(output, f.data[PREFIX + target..PREFIX + target + PIECE]);
    release.notify_one();
    server.abort();
    let live = f.torrent.live().unwrap();
    assert_eq!(live.stats_snapshot().downloaded_and_checked_pieces, 2);
    let stats = f.transfer.webseed.get().unwrap().stats();
    assert_eq!(stats["webSeedVerifiedBytes"], 2 * PIECE);
    assert!(live.webseed_needed(1, true));
    assert!(live.webseed_needed(3, true));
    assert!(live.webseed_needed(6, true));
    f.close().await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn exact_range_with_wrong_hash_rejects_the_source() -> Result<()> {
    let f = Fixture::new(false).await?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let seed = webseed::test_source(listener.local_addr()?);
    f.mirror(format!("{}film.mp4", seed.url()));
    let offset = PIECE - PREFIX;
    let app = Router::new().route(
        "/film.mp4",
        get(move || async move {
            let range = format!("bytes {offset}-{}/{VIDEO}", offset + PIECE - 1);
            (StatusCode::PARTIAL_CONTENT, [(header::CONTENT_RANGE, range)], vec![1u8; PIECE])
        }),
    );
    let server = tokio::spawn(serve_ranges(listener, app));
    let seeds = f.transfer.webseed.get().unwrap().clone();
    let reader = Reader {
        torrent: f.torrent.clone(),
        seeds: seeds.clone(),
        metadata: f.torrent.with_metadata(Arc::clone)?,
        base: PREFIX as u64,
        end: VIDEO as u64,
        stop: f.transfer.stop.child_token(),
    };
    timeout(WAIT, reader.fetch(1)).await?;
    assert!(seeds.fetch_piece(offset as i64, PIECE).await.is_err());
    assert_eq!(seeds.stats()["webSeedBytes"], PIECE);
    assert_eq!(seeds.stats()["webSeedVerifiedBytes"], 0);
    assert_eq!(f.torrent.live().unwrap().get_approx_have_bytes(), 0);
    assert!(f.torrent.read_verified_at(1, offset as u64, &mut [0; 1]).is_err());
    server.abort();
    f.close().await
}

async fn block_message(socket: &mut TcpStream, kind: u8, piece: u32) -> Result<usize> {
    loop {
        let n = socket.read_u32().await? as usize;
        assert!(n <= 4096);
        let mut msg = vec![0; n];
        socket.read_exact(&mut msg).await?;
        if msg.first() == Some(&kind) {
            assert_eq!(n, 13);
            assert_eq!(msg[1..5], piece.to_be_bytes());
            assert_eq!(msg[9..13], 16384u32.to_be_bytes());
            return Ok(u32::from_be_bytes(msg[5..9].try_into()?) as usize);
        }
    }
}

async fn send_block(socket: &mut TcpStream, index: u32, offset: usize, data: &[u8]) -> Result<()> {
    socket.write_u32(9 + data.len() as u32).await?;
    socket.write_u8(7).await?;
    socket.write_u32(index).await?;
    socket.write_u32(offset as u32).await?;
    socket.write_all(data).await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mirror_wins_partial_piece_and_peer_keeps_serving() -> Result<()> {
    timeout(WAIT, async {
        let f = Fixture::new(false).await?;
        let live = f.torrent.live().unwrap();
        let mut stream = f.torrent.clone().stream(1)?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        assert!(live.add_peer_if_not_seen(listener.local_addr()?)?);
        let (mut socket, _) = listener.accept().await?;
        let mut frame = [0; 68];
        socket.read_exact(&mut frame).await?;
        assert_eq!(&frame[..20], b"\x13BitTorrent protocol");
        frame[20..28].fill(0);
        frame[48..].fill(42);
        socket.write_all(&frame).await?;
        socket.write_all(&[0, 0, 0, 2, 5, 0x80, 0, 0, 0, 1, 1]).await?;
        let mut pending = HashSet::new();
        for _ in 0..4 {
            pending.insert(block_message(&mut socket, 6, 0).await?);
        }
        assert!(pending.remove(&0));
        send_block(&mut socket, 0, 0, &f.data[..16384]).await?;
        while live.stats_snapshot().fetched_bytes == 0 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(live.webseed_needed(0, true));
        let mut accepted = 0usize;
        let mut count = |len: usize| accepted += len;
        assert!(live.inject_webseed_piece_with(
            0, &f.data[..PIECE], &f.transfer.stop, &mut count,
        )?);
        for _ in 0..3 {
            let offset = block_message(&mut socket, 8, 0).await?;
            assert!(pending.remove(&offset));
        }
        // A stale, incorrect reply must neither overwrite nor disconnect.
        send_block(&mut socket, 0, 16384, &[0; 16384]).await?;
        socket.write_all(&[0, 0, 0, 5, 4, 0, 0, 0, 1]).await?;
        for block in 0..4 {
            let offset = block_message(&mut socket, 6, 1).await?;
            if block == 0 {
                // The peer owns the next piece but has not sent any bytes.
                // Leave it a head start, then hedge only the adjacent gap.
                assert!(!live.webseed_candidate(1, 1));
                while !live.webseed_candidate(1, 1) {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                assert!(!live.webseed_candidate(1, 2));
            }
            let at = PIECE + offset;
            send_block(&mut socket, 1, offset, &f.data[at..at + 16384]).await?;
        }
        let mut output = vec![0; 2 * PIECE - PREFIX];
        stream.read_exact(&mut output).await?;
        assert_eq!(output, f.data[PREFIX..2 * PIECE]);
        // A valid HTTP response for a peer's already-verified piece is a
        // successful read race, but it contributed no new bytes to the cache.
        assert!(live.inject_webseed_piece_with(
            1, &f.data[PIECE..2 * PIECE], &f.transfer.stop, &mut count,
        )?);
        assert_eq!(accepted, PIECE);
        let stats = live.stats_snapshot();
        assert_eq!(stats.downloaded_and_checked_pieces, 2);
        assert_eq!(stats.fetched_bytes, (PIECE + 16384) as u64);
        f.close().await
    })
    .await?
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn probe_cannot_fetch_or_inject_a_mirror_piece() -> Result<()> {
    let f = Fixture::new(true).await?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let seed = webseed::test_source(listener.local_addr()?);
    f.mirror(format!("{}film.mp4", seed.url()));
    let stop = &f.transfer.stop;
    assert!(start(&f.transfer, &f.torrent, 1, 0, 8192, stop).0.is_none());
    let live = f.torrent.live().unwrap();
    assert!(!live.webseed_needed(0, true));
    assert!(live.inject_webseed_piece(0, &f.data[..PIECE], stop).is_err());
    assert_eq!(live.get_approx_have_bytes(), 0);
    assert_eq!(f.transfer.quota.as_ref().unwrap().received(), 0);
    f.close().await
}
