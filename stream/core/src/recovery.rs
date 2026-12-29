//! V1 recovery is scoped to a pending foreground body read. Never replace
//! the torrent, its storage, the reader or the loopback listener.
use crate::{Transfer, dual_stack, peer_pool};
use futures_util::{StreamExt, future::BoxFuture, stream};
use librqbit::{ManagedTorrent, Session};
use std::{
    sync::{Arc, atomic::Ordering},
    time::{Duration, Instant},
};
use tokio::time::{MissedTickBehavior, interval, timeout};

const RETRY_GAPS: [Duration; 2] = [Duration::from_secs(8), Duration::from_secs(20)];
const SEARCH_LIMIT: Duration = Duration::from_secs(6);
const STARTUP_HTTPS_GAP: Duration = Duration::from_secs(10);
const HTTPS_RETRY_GAP: Duration = Duration::from_secs(600);

#[derive(Default)]
pub(crate) struct HttpsLookup {
    pub first: Option<(Instant, u64)>,
    pub recovery: Option<Instant>,
    pub failed: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct Progress {
    ticket: u64,
    served: u64,
    network: u64,
}

// Only the outstanding foreground read defines progress. Other peers may
// be verifying distant pieces while the next decoder byte is still missing.
fn pending(transfer: &Transfer) -> Option<Progress> {
    let ticket = {
        let read = transfer.read.lock().unwrap();
        read.waiting?;
        if read.cancel.is_cancelled() {
            return None;
        }
        read.ticket
    };
    Some(Progress {
        ticket,
        served: transfer.served.load(Ordering::Relaxed),
        network: peer_pool::generation(),
    })
}

#[derive(Default)]
struct Retry {
    auto_playback: bool,
    last: Option<Progress>,
    since: Option<Instant>,
    served: u64,
    attempts: usize,
    next: Option<Instant>,
}

#[derive(Debug, PartialEq, Eq)]
enum Step {
    Clear,
    Wait,
    Try,
}

impl Retry {
    fn observe(&mut self, now: Instant, current: Option<Progress>, live: usize) -> Step {
        // Changing the read or network cancels the pending search. Only
        // serving data to the decoder replenishes the retry budget.
        if self.last != current {
            self.last = current;
            self.since = current.map(|_| now);
            if let Some(p) = current
                && p.served != self.served
            {
                self.served = p.served;
                self.attempts = 0;
            }
            return Step::Clear;
        }
        let Some(since) = self.since else {
            return Step::Clear;
        };
        let grace = Duration::from_secs(if live == 0 { 3 } else { 8 });
        if (!self.auto_playback && self.served == 0)
            || now.duration_since(since) < grace
            || self.attempts > RETRY_GAPS.len()
            || self.next.is_some_and(|t| t > now)
        {
            return Step::Wait;
        }
        let gap = RETRY_GAPS
            .get(self.attempts)
            .copied()
            .unwrap_or(RETRY_GAPS[1]);
        self.next = Some(now + gap);
        self.attempts += 1;
        Step::Try
    }
}

struct Status<'a>(&'a Transfer, Option<&'static str>);

impl Status<'_> {
    fn set(&mut self, phase: Option<&'static str>) {
        if self.1 == phase {
            return;
        }
        self.1 = phase;
        let mut state = self.0.state.lock().unwrap();
        if let Some(phase) = phase {
            state["recovery"] = phase.into();
        } else if let Some(fields) = state.as_object_mut() {
            fields.remove("recovery");
        }
    }
}

impl Drop for Status<'_> {
    fn drop(&mut self) {
        self.set(None);
    }
}

fn https_deadline(auto_playback: bool, lookup: HttpsLookup, ready: Instant) -> Instant {
    if let Some(started) = lookup.recovery {
        started + HTTPS_RETRY_GAP
    } else if auto_playback {
        lookup
            .first
            .map_or(ready, |(started, _)| started + STARTUP_HTTPS_GAP)
    } else {
        ready + Duration::from_secs(60)
    }
}

pub(crate) async fn watch(
    transfer: &Transfer,
    session: &Arc<Session>,
    torrent: &Arc<ManagedTorrent>,
    initial_network: u64,
    allow_https: bool,
    auto_playback: bool,
    https_lookup: HttpsLookup,
) {
    if transfer.quota.is_some() {
        transfer.stop.cancelled().await;
        return;
    }
    let mut status = Status(transfer, None);
    let mut retry = Retry {
        auto_playback,
        ..Default::default()
    };
    let mut search: Option<BoxFuture<'_, ()>> = None;
    // A recent startup lookup gets time to settle. Abandoning a range or
    // seeking does not replenish this session's HTTPS budget.
    let mut https_after = https_deadline(auto_playback, https_lookup, Instant::now());
    let mut tick = interval(Duration::from_millis(300));
    tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            biased;
            _ = transfer.stop.cancelled() => return,
            _ = tick.tick() => {}
            _ = async { search.as_mut().unwrap().await }, if search.is_some() => search = None,
        }
        let now = Instant::now();
        let Some((progress, live)) =
            pending(transfer).and_then(|progress| Some((progress, torrent.live()?)))
        else {
            search = None;
            retry.observe(now, None, 0);
            status.set(None);
            continue;
        };
        let stats = live.stats_snapshot();
        let mut queued = 0;
        match retry.observe(now, Some(progress), stats.peer_stats.live) {
            Step::Clear => {
                search = None;
                status.set(None);
                continue;
            }
            Step::Wait if status.1.is_none() => continue,
            Step::Wait => {}
            Step::Try => {
                if pending(transfer) != Some(progress) || transfer.stop.is_cancelled() {
                    continue;
                }
                if progress.network == initial_network {
                    queued = live.reconnect_verified_peers(4);
                }
                // Give previously useful peers first chance. Offline fixtures
                // and disabled DHT sessions must never initiate network lookup.
                if (queued == 0 || retry.attempts > 1)
                    && session.get_dht().is_some()
                    && !live.info().private
                {
                    let https = allow_https && now >= https_after;
                    if https {
                        https_after = now + HTTPS_RETRY_GAP;
                    }
                    search = Some(Box::pin(async move {
                        let _ = timeout(
                            SEARCH_LIMIT,
                            find(transfer, torrent, progress, https, auto_playback),
                        )
                        .await;
                    }));
                }
            }
        }
        status.set(Some(if queued != 0 || stats.peer_stats.connecting != 0 {
            "reconnecting"
        } else if search.is_some() {
            "searching"
        } else {
            "waiting"
        }));
    }
}

async fn find(
    transfer: &Transfer,
    torrent: &Arc<ManagedTorrent>,
    progress: Progress,
    https: bool,
    auto_playback: bool,
) {
    if transfer.stop.is_cancelled() || pending(transfer) != Some(progress) {
        return;
    }
    let hash = torrent.info_hash();
    // Reacquire rather than using a session's cancelled pre-switch DHT.
    // No new UDP tracker announces or listener ports are needed here.
    let v4 = async_stream::stream! {
        if let Ok(lease) = peer_pool::acquire(true).await
            && lease.generation() == progress.network
            && let Some(dht) = lease.handle()
        {
            let mut peers = dht.get_peers(hash, None);
            while let Some(peer) = peers.next().await {
                yield peer;
            }
        }
    };
    let v6 = dual_stack::discover(hash, &[], transfer.stop.clone());
    let ordinary = stream::select(v4, v6);
    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    let ordinary = stream::select(
        ordinary,
        async_stream::stream! {
            if https {
                let size = transfer.state.lock().unwrap()["bytes"].as_u64().unwrap_or(1);
                let verified = torrent.live().map_or(0, |live| live.get_downloaded_bytes());
                if let Ok(peers) = crate::discovery::supplemental_peers(
                    &hash.0, size.saturating_sub(verified), auto_playback, false, None,
                ).await {
                    for peer in peers {
                        yield peer;
                    }
                }
            }
        },
    );
    #[cfg(not(any(windows, target_os = "android", target_vendor = "apple")))]
    let _ = (https, auto_playback);
    let mut peers = ordinary.take(128).boxed();
    let mut added = 0;
    while let Some(addr) = peers.next().await {
        if !dual_stack::public_peer(addr) {
            continue;
        }
        let Some(live) = torrent.live() else { return };
        if transfer.stop.is_cancelled() || pending(transfer) != Some(progress) {
            return;
        }
        match live.add_peer_if_not_seen(addr) {
            Ok(true) => added += 1,
            Ok(false) => continue,
            Err(_) => return,
        }
        if added == 24 {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use anyhow::{Context, Result, ensure};
    use base64::{Engine, engine::general_purpose::STANDARD};
    use librqbit::{CreateTorrentOptions, Magnet, create_torrent};
    use serde_json::{Value, json};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
    };

    #[test]
    fn recovery_can_use_https_on_the_second_round_after_startup_lookup() {
        let start = Instant::now();
        let mut retry = Retry::default();
        let progress = Progress {
            ticket: 1,
            served: 8192,
            network: 1,
        };
        assert_eq!(retry.observe(start, Some(progress), 0), Step::Clear);
        let recent = https_deadline(
            true,
            HttpsLookup {
                first: Some((start, 1)),
                ..Default::default()
            },
            start,
        );
        let nobody_looked = https_deadline(true, HttpsLookup::default(), start);
        let normal = https_deadline(
            false,
            HttpsLookup {
                first: Some((start, 1)),
                ..Default::default()
            },
            start,
        );
        let first = start + Duration::from_secs(3);
        let second = start + Duration::from_secs(11);
        let last = start + Duration::from_secs(31);
        assert_eq!(retry.observe(first, Some(progress), 0), Step::Try);
        assert!(nobody_looked <= first && first < recent);
        assert_eq!(retry.observe(second, Some(progress), 0), Step::Try);
        assert!(recent <= second);
        assert_eq!(retry.observe(last, Some(progress), 0), Step::Try);
        assert!(last < normal);
        let startup_retry = HttpsLookup {
            first: Some((start, 1)),
            recovery: Some(second),
            failed: true,
        };
        assert_eq!(
            https_deadline(true, startup_retry, last),
            second + HTTPS_RETRY_GAP
        );
    }

    #[test]
    fn retry_budget_is_replenished_only_by_serving_playback_data() {
        for (initial_live, live, grace) in [(0, 0, 3), (0, 1, 8), (1, 0, 3), (1, 6, 8)] {
            let start = Instant::now();
            let mut retry = Retry::default();
            let mut at = |second, p| {
                let peers = if second < 64 { initial_live } else { live };
                retry.observe(start + Duration::from_secs(second), p, peers)
            };
            let mut p = Progress {
                ticket: 1,
                served: 0,
                network: 1,
            };
            assert_eq!(at(0, None), Step::Clear);
            assert_eq!(at(1, Some(p)), Step::Clear);
            assert_eq!(at(60, Some(p)), Step::Wait);

            p.served = 8192;
            assert_eq!(at(61, Some(p)), Step::Clear);
            let deadlines = [grace, grace + 8, grace + 28];
            for elapsed in 1..=60 {
                let expected = if deadlines.contains(&elapsed) {
                    Step::Try
                } else {
                    Step::Wait
                };
                assert_eq!(
                    at(61 + elapsed, Some(p)),
                    expected,
                    "initial_live={initial_live}, live={live}, elapsed={elapsed}"
                );
            }

            p.ticket += 1;
            assert_eq!(at(122, Some(p)), Step::Clear);
            assert_eq!(at(182, Some(p)), Step::Wait);
            p.network += 1;
            assert_eq!(at(183, Some(p)), Step::Clear);
            assert_eq!(at(243, Some(p)), Step::Wait);
            assert_eq!(at(244, None), Step::Clear);
            assert_eq!(at(245, Some(p)), Step::Clear);
            assert_eq!(at(305, Some(p)), Step::Wait);

            p.served += 8192;
            assert_eq!(at(306, Some(p)), Step::Clear);
            assert_eq!(at(306 + grace - 1, Some(p)), Step::Wait);
            assert_eq!(at(306 + grace, Some(p)), Step::Try);
        }
    }

    #[test]
    fn background_downloads_do_not_reset_a_stalled_read_or_cancel_its_search() {
        let transfer = crate::tests::test_transfer();
        transfer.served.store(8192, Ordering::Relaxed);
        let body = transfer.begin_body();
        let read = transfer.begin_read(&body).unwrap();
        let stalled = pending(&transfer).unwrap();
        let mut retry = Retry::default();
        let start = Instant::now();
        for second in 0..=12 {
            {
                let mut state = transfer.state.lock().unwrap();
                state["received"] = json!(second * 65536);
                state["verifiedPieces"] = json!(second);
            }
            let current = pending(&transfer);
            assert!(current == Some(stalled));
            let step = retry.observe(start + Duration::from_secs(second), current, 2);
            assert_eq!(
                step,
                match second {
                    0 => Step::Clear,
                    8 => Step::Try,
                    _ => Step::Wait,
                }
            );
        }
        drop(read);
        assert!(pending(&transfer).is_none());
        let _next = transfer.begin_read(&body).unwrap();
        assert!(pending(&transfer) != Some(stalled));
    }

    // Each connection offers exactly one piece. The second one must be
    // requested from the same address, with piece zero still in local storage.
    async fn send_piece(mut socket: TcpStream, index: u8, data: &[u8]) -> Result<TcpStream> {
        let mut handshake = [0; 68];
        socket.read_exact(&mut handshake).await?;
        ensure!(&handshake[..20] == b"\x13BitTorrent protocol");
        handshake[20..28].fill(0);
        handshake[48..].copy_from_slice(b"-TG0001-123456789012");
        socket.write_all(&handshake).await?;
        socket
            .write_all(&[0, 0, 0, 2, 5, 0x80 >> index, 0, 0, 0, 1, 1])
            .await?;
        loop {
            let len = socket.read_u32().await? as usize;
            ensure!((1..=64).contains(&len));
            let mut message = vec![0; len];
            socket.read_exact(&mut message).await?;
            if message[0] != 6 {
                continue;
            }
            ensure!(len == 13 && message[1..5] == u32::from(index).to_be_bytes());
            ensure!(message[5..9] == [0; 4] && message[9..] == (data.len() as u32).to_be_bytes());
            socket.write_u32(data.len() as u32 + 9).await?;
            socket.write_u8(7).await?;
            socket.write_all(&message[1..9]).await?;
            socket.write_all(data).await?;
            return Ok(socket);
        }
    }

    async fn read(
        client: &reqwest::Client,
        url: &str,
        start: usize,
        expected: &[u8],
    ) -> Result<()> {
        let response = client
            .get(url)
            .header(
                "Range",
                format!("bytes={start}-{}", start + expected.len() - 1),
            )
            .send()
            .await
            .map_err(reqwest::Error::without_url)?;
        ensure!(response.status() == 206);
        let body = response
            .bytes()
            .await
            .map_err(reqwest::Error::without_url)?;
        ensure!(body.as_ref() == expected);
        Ok(())
    }

    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn supplementary_supplier_unblocks_header_while_other_pieces_are_ready() -> Result<()> {
        check_header_supplier(false).await
    }

    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn late_tracker_unblocks_header_after_other_pieces_were_verified() -> Result<()> {
        check_header_supplier(true).await
    }

    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    async fn check_header_supplier(late: bool) -> Result<()> {
        use crate::{AddTorrentOptions, SessionOptions, Source, manifest, storage};
        use librqbit::storage::StorageFactoryExt;
        use std::io::SeekFrom;
        use tokio::io::AsyncSeekExt;

        let root = tempfile::tempdir()?;
        let path = root.path().join("startup.mp4");
        let mut head = vec![27; 16 * 1024];
        head[..16].copy_from_slice(b"\0\0\0\x10ftypisom\0\0\0\0");
        let tail = vec![63; 8192];
        std::fs::write(&path, [&head[..], &tail[..]].concat())?;
        let created = create_torrent(
            &path,
            CreateTorrentOptions {
                piece_length: Some(head.len() as u32),
                ..Default::default()
            },
        )
        .await?;
        let transfer = crate::tests::test_transfer();
        transfer.state.lock().unwrap()["stream"] = json!("startup");
        let video = manifest::validate(&created.as_bytes()?, None, vec![])?;
        let tail_peer = TcpListener::bind("127.0.0.1:0").await?;
        let head_peer = TcpListener::bind("127.0.0.1:0").await?;
        let session = Session::new_with_opts(
            root.path().into(),
            SessionOptions {
                disable_dht: true,
                ..Default::default()
            },
        )
        .await?;
        let torrent = crate::add_video(
            &session,
            &video,
            AddTorrentOptions {
                only_files: Some(vec![video.index]),
                initial_peers: Some(vec![tail_peer.local_addr()?]),
                storage_factory: Some(
                    storage::SelectedStorage {
                        folder: root.path().into(),
                        video: video.index,
                    }
                    .boxed(),
                ),
                ..Default::default()
            },
        )
        .await?;
        let _tail = timeout(Duration::from_secs(5), async {
            let mut reader = torrent.clone().stream(video.index)?;
            reader.seek(SeekFrom::Start(head.len() as u64)).await?;
            let prime = async {
                let mut received = vec![0; tail.len()];
                reader.read_exact(&mut received).await?;
                ensure!(received == tail);
                Ok(())
            };
            let (socket, ()) = tokio::try_join!(
                async { send_piece(tail_peer.accept().await?.0, 1, &tail).await },
                prime,
            )?;
            Ok::<_, anyhow::Error>(socket)
        })
        .await??;
        let head_addr = head_peer.local_addr()?;
        let tail_addr = tail_peer.local_addr()?;
        let started = Instant::now();
        let lookup = (!late).then_some(async {
            assert!(
                started.elapsed() < Duration::from_secs(1),
                "unexpected discovery grace"
            );
            let snapshot = torrent.live().unwrap().stats_snapshot();
            assert_eq!(snapshot.downloaded_and_checked_pieces, 1);
            assert!(snapshot.fetched_bytes > 0);
            assert!(transfer.state.lock().unwrap()["headerReady"].is_null());
            Some(vec![head_addr])
        });
        // In the late case the metadata stage already used the first batch.
        // Its sole supplier has delivered piece 1 but does not have piece 0.
        let remaining = late.then(|| {
            let (send, receive) = tokio::sync::oneshot::channel();
            let batches = stream::iter([Ok(vec![tail_addr]), Ok(vec![head_addr, head_addr])]);
            let _ = send.send(crate::discovery::TrackerTail::new(peer_pool::generation(), batches));
            receive
        });
        let (ready, _head) = timeout(Duration::from_secs(7), async {
            tokio::try_join!(
                transfer.head_with_discovery(&torrent, &video, lookup, remaining, root.path(), true),
                async { send_piece(head_peer.accept().await?.0, 0, &head).await }
            )
        })
        .await??;
        eprintln!(
            "supplemental peer to verified header (including discovery delay): {:?}",
            started.elapsed()
        );
        assert!(Arc::ptr_eq(&ready, &torrent));
        assert_eq!(transfer.state.lock().unwrap()["headerReady"], true);
        if late {
            assert!(started.elapsed() >= Duration::from_secs(2));
            assert_eq!(transfer.state.lock().unwrap()["startupPeers"], 1);
        }
        let client = reqwest::Client::builder().no_proxy().build()?;
        let player = async {
            let url = loop {
                if let Some(url) = transfer.state.lock().unwrap()["url"].as_str() {
                    break url.to_owned();
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            };
            read(&client, &url, 0, &head).await?;
            read(&client, &url, head.len(), &tail).await
        };
        tokio::select! {
            result = timeout(Duration::from_secs(4), player) => result??,
            result = transfer.expose(&video, Source::V1(ready, video.index)) => result?,
        }
        session.stop().await;
        Ok(())
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn verified_supplier_returns_without_reopening_or_losing_the_first_piece() -> Result<()> {
        verified_supplier_returns(false).await
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn automatic_playback_recovers_before_the_first_range_delivers_any_bytes() -> Result<()> {
        verified_supplier_returns(true).await
    }

    async fn verified_supplier_returns(auto_playback: bool) -> Result<()> {
        let root = tempfile::tempdir()?;
        let path = root.path().join("recovery.mp4");
        let mut head = vec![27; 16 * 1024];
        head[..16].copy_from_slice(b"\0\0\0\x10ftypisom\0\0\0\0");
        let tail = vec![63; 8192];
        std::fs::write(&path, [&head[..], &tail[..]].concat())?;
        let torrent = create_torrent(
            &path,
            CreateTorrentOptions {
                piece_length: Some(head.len() as u32),
                ..Default::default()
            },
        )
        .await?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let call = |msg: Value| crate::command(msg.to_string().as_bytes());
        let open = call(json!({
            "op":"btOpen",
            "input":Magnet::from_id20(torrent.info_hash(), vec![], None).to_string(),
            "metadata":STANDARD.encode(torrent.as_bytes()?),
            "peer": listener.local_addr()?,
            "folder":root.path().join("cache"),
            "autoPlayback":auto_playback,
        }))?;
        let id = open["stream"].as_str().context("missing stream")?;
        let stats = || call(json!({"op":"btStats","stream":id}));
        let result = timeout(Duration::from_secs(14), async {
            let first = send_piece(listener.accept().await?.0, 0, &head).await?;
            let url = loop {
                let state = stats()?;
                ensure!(state["failure"].is_null());
                if let Some(url) = state["url"].as_str() {
                    break url.to_owned();
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            };
            let client = reqwest::Client::builder().no_proxy().build()?;
            if !auto_playback {
                read(&client, &url, 0, &head).await?;
            }
            drop(first);
            let return_to_swarm = async {
                let (second, _) = listener.accept().await?;
                let before = loop {
                    let state = stats()?;
                    if state["recovery"].is_string() {
                        break state;
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                };
                ensure!(before["url"] == url && before["verifiedPieces"] == 1);
                ensure!(
                    before["waitSeconds"].as_f64().unwrap() >= 3.
                        && before["videoServedBytes"] == if auto_playback { 0 } else { head.len() }
                );
                send_piece(second, 1, &tail).await
            };
            let (second, ()) =
                tokio::try_join!(return_to_swarm, read(&client, &url, head.len(), &tail))?;
            drop(second);
            read(&client, &url, 0, &head).await?;
            loop {
                let after = stats()?;
                ensure!(after["url"] == url && after["failure"].is_null());
                if after["recovery"].is_null() && after["verifiedPieces"] == 2 {
                    ensure!(
                        after["handshakes"] == 2 && after["received"] == head.len() + tail.len()
                    );
                    break;
                }
                tokio::time::sleep(Duration::from_millis(30)).await;
            }
            Ok::<_, anyhow::Error>(())
        })
        .await;
        call(json!({"op":"btClose","stream":id}))?;
        result?
    }
}
