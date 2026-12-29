use anyhow::{Result, ensure};
use librqbit_bencode::{BencodeValue, ByteBuf, dyn_from_bytes};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

const MAX_PEERS: usize = 40;

#[derive(Debug)]
struct TrackersUnavailable(Vec<&'static str>);

impl std::fmt::Display for TrackersUnavailable {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("固定 HTTPS Tracker 均未返回有效节点列表")
    }
}

impl std::error::Error for TrackersUnavailable {}

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
pub(crate) use trackers::peers as supplemental_peers;

#[cfg(any(test, windows, target_os = "android", target_vendor = "apple"))]
pub(crate) struct TrackerTail {
    network: u64,
    resume: tokio::time::Instant,
    batches: futures_util::stream::BoxStream<'static, Result<Vec<SocketAddr>>>,
}

#[cfg(any(test, windows, target_os = "android", target_vendor = "apple"))]
mod trackers {
    use super::{MAX_PEERS, TrackerTail, TrackersUnavailable, compact};
    use crate::{dual_stack, peer_pool};
    use anyhow::{Result, ensure};
    use futures_util::{StreamExt, stream::FuturesUnordered};
    use std::{net::SocketAddr, sync::Mutex, time::Duration};
    use togata_stream::mobile::{HTTPS_TRACKERS, TrackerIssue, tracker_announce};
    use tokio::{
        sync::oneshot,
        time::{Instant, timeout_at},
    };
    use tokio_util::sync::CancellationToken;

    const COUNT: usize = HTTPS_TRACKERS.len();
    const MAX_AGE: Duration = Duration::from_secs(300);
    const HEDGE: Duration = Duration::from_millis(250);
    const COLLECT: Duration = Duration::from_millis(100);
    const HEADER_GRACE: Duration = Duration::from_secs(2);

    impl TrackerTail {
        pub(crate) fn new(
            network: u64,
            batches: impl futures_util::Stream<Item = Result<Vec<SocketAddr>>> + Send + 'static,
        ) -> Self {
            Self {
                network,
                resume: Instant::now() + HEADER_GRACE,
                batches: batches.boxed(),
            }
        }

        pub(super) async fn deliver(
            mut self,
            stop: &CancellationToken,
            mut offer: impl FnMut(Vec<SocketAddr>) -> bool,
        ) {
            let current = || !stop.is_cancelled() && self.network == peer_pool::generation();
            let resume = async {
                tokio::time::sleep_until(self.resume).await;
                // Recheck before polling, including after a network change
                // while a request was asleep. Never start a stale announce.
                while let Some(batch) = std::future::poll_fn(|cx| {
                    if current() {
                        self.batches.poll_next_unpin(cx)
                    } else {
                        std::task::Poll::Ready(None)
                    }
                })
                .await
                {
                    if !current() {
                        break;
                    }
                    if let Ok(peers) = batch && !peers.is_empty() && !offer(peers) {
                        break;
                    }
                }
            };
            tokio::select! {
                biased;
                _ = stop.cancelled() => {}
                _ = resume => {}
            }
        }
    }

    // Only per-endpoint timing and outcome, never a hash, query or peer list.
    #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
    enum Outcome {
        Useful,
        Unknown,
        Empty,
        Failed,
    }

    #[derive(Clone, Copy)]
    struct Sample {
        at: Instant,
        outcome: Outcome,
        elapsed: Duration,
    }

    #[derive(Default)]
    struct History {
        network: u64,
        samples: [Option<Sample>; COUNT],
    }

    impl History {
        fn plan(&mut self, network: u64, now: Instant) -> ([usize; COUNT], usize) {
            if self.network != network {
                self.network = network;
                self.samples.fill(None);
            }
            let mut order = std::array::from_fn(|i| i);
            let rank = |i: usize| {
                self.samples[i]
                    .filter(|sample| now.saturating_duration_since(sample.at) < MAX_AGE)
                    .map_or((Outcome::Unknown, Duration::ZERO), |s| {
                        (s.outcome, s.elapsed)
                    })
            };
            order.sort_by_key(|&i| rank(i));
            let first_batch = if rank(order[0]).0 == Outcome::Useful {
                1
            } else {
                2
            };
            (order, first_batch)
        }
    }

    async fn race<F, Fut>(
        history: &Mutex<History>,
        tail: Option<oneshot::Sender<TrackerTail>>,
        query: F,
    ) -> Result<Vec<SocketAddr>>
    where
        F: Fn(usize) -> Fut,
        Fut: Future<Output = Result<Vec<SocketAddr>>> + Send + 'static,
    {
        let network = peer_pool::generation();
        let started = Instant::now();
        let (order, first_batch) = history.lock().unwrap().plan(network, started);
        let mut remaining = order.into_iter();
        let launch = |i| {
            let request = query(i);
            async move {
                let start = Instant::now();
                (i, request.await, start.elapsed())
            }
        };

        // Fast failure advances the next endpoint immediately. A slow first
        // batch gets a head start but cannot hold the rest until its timeout.
        let mut pending = FuturesUnordered::new();
        for i in remaining.by_ref().take(first_batch) {
            pending.push(launch(i));
        }
        let mut deadline = Instant::now() + HEDGE;
        let mut valid = false;
        let mut failures = Vec::with_capacity(COUNT);
        let mut peers = Vec::new();
        while !pending.is_empty() {
            let response = if peers.is_empty() && remaining.len() == 0 {
                pending.next().await
            } else {
                timeout_at(deadline, pending.next()).await.unwrap_or(None)
            };
            ensure!(peer_pool::generation() == network, "BT 查找期间网络已切换");
            if let Some((i, result, elapsed)) = response {
                let outcome = match result {
                    Ok(batch) => {
                        valid = true;
                        if batch.is_empty() {
                            Outcome::Empty
                        } else {
                            if peers.is_empty() {
                                deadline = Instant::now() + COLLECT;
                            }
                            peers.extend(batch);
                            Outcome::Useful
                        }
                    }
                    Err(error) => {
                        let code = error.downcast_ref::<TrackerIssue>().map_or("other", |e| e.0);
                        if !failures.contains(&code) {
                            failures.push(code);
                        }
                        Outcome::Failed
                    }
                };
                let mut history = history.lock().unwrap();
                if history.network == network {
                    history.samples[i] = Some(Sample {
                        at: Instant::now(),
                        outcome,
                        elapsed,
                    });
                }
            } else if !peers.is_empty() {
                break;
            } else if first_batch == 1 {
                // Forget a stalled leader's old timing. A concurrent or late
                // completed request supplies a more useful observation.
                let mut history = history.lock().unwrap();
                let leader = order[0];
                if history.network == network
                    && history.samples[leader].is_some_and(|s| s.at < started)
                {
                    history.samples[leader] = None;
                }
            }
            if peers.len() >= MAX_PEERS {
                break;
            }
            if peers.len() < 4
                && let Some(i) = remaining.next()
            {
                pending.push(launch(i));
                if peers.is_empty() {
                    deadline = Instant::now() + HEDGE;
                }
            }
        }
        ensure!(valid, TrackersUnavailable(failures));
        let peers = dual_stack::balanced(peers, MAX_PEERS);
        if let Some(send) = tail
            && !peers.is_empty()
            && (!pending.is_empty() || remaining.len() != 0)
        {
            // Move the original requests, including any already running on
            // Android. Pushing a new future does not poll it or send an announce.
            for i in remaining {
                pending.push(launch(i));
            }
            let _ = send.send(TrackerTail::new(network, pending.map(|(_, result, _)| result)));
        }
        Ok(peers)
    }

    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    pub(crate) async fn peers(
        hash: &[u8; 20],
        left: u64,
        auto_playback: bool,
        prefer_system_proxy: bool,
        tail: Option<oneshot::Sender<TrackerTail>>,
    ) -> Result<Vec<SocketAddr>> {
        static HISTORY: std::sync::LazyLock<Mutex<History>> =
            std::sync::LazyLock::new(Default::default);
        let info_hash: String = hash.iter().map(|byte| format!("%{byte:02X}")).collect();
        let mut random = [0; 6];
        getrandom::fill(&mut random).map_err(|_| anyhow::anyhow!("无法生成 BT 查找标识"))?;
        let suffix: String = random.iter().map(|byte| format!("{byte:02x}")).collect();
        let query = format!(
            "?info_hash={info_hash}&peer_id=-TG3100-{suffix}&port=6881&downloaded=0&uploaded=0&left={}&compact=1&numwant={MAX_PEERS}&event=started",
            left.max(1)
        );
        let ipv6 = !auto_playback || dual_stack::has_ipv6_route();
        race(&HISTORY, tail, |i| {
            let url = format!("{}{query}", HTTPS_TRACKERS[i]);
            async move {
                let bytes = tracker_announce(&url, prefer_system_proxy).await?;
                compact(&bytes, ipv6).map_err(|error| {
                    if error.is::<TrackerIssue>() {
                        error
                    } else {
                        error.context(TrackerIssue("malformed"))
                    }
                })
            }
        })
        .await
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn batch() -> Vec<SocketAddr> {
            (1..=5)
                .map(|port| SocketAddr::from(([8, 8, 8, 8], port)))
                .collect()
        }

        #[tokio::test]
        async fn slow_header_resumes_the_pending_request_and_polls_the_unused_tracker_once() -> Result<()> {
            use std::sync::Arc;
            let history = Mutex::new(History::default());
            let calls = Arc::new(Mutex::new([0; COUNT]));
            let slow = Arc::new(tokio::sync::Notify::new());
            let (send, receive) = oneshot::channel();
            let first = race(&history, Some(send), |i| {
                let calls = calls.clone();
                let slow = slow.clone();
                async move {
                    calls.lock().unwrap()[i] += 1;
                    if i == 1 {
                        return Ok(batch());
                    }
                    if i == 0 {
                        slow.notified().await;
                    }
                    Ok(vec![SocketAddr::from(([8, 8, 4, 4], 80 + i as u16))])
                }
            });
            assert_eq!(tokio::time::timeout(Duration::from_secs(1), first).await??, batch());
            let mut tail = receive.await?;
            assert_eq!(*calls.lock().unwrap(), [1, 1, 0]);
            // The first request can finish while its future is parked.
            slow.notify_one();
            tail.resume = Instant::now();
            let mut ports = Vec::new();
            let stop = CancellationToken::new();
            let follow = tail.deliver(&stop, |peers| {
                ports.extend(peers.into_iter().map(|peer| peer.port()));
                true
            });
            tokio::time::timeout(Duration::from_secs(1), follow).await?;
            ports.sort_unstable();
            assert_eq!(ports, [80, 82]);
            assert_eq!(*calls.lock().unwrap(), [1, 1, 1]);
            Ok(())
        }

        #[tokio::test]
        async fn fast_header_cancel_or_changed_network_never_polls_unused_trackers() -> Result<()> {
            let history = Mutex::new(History::default());
            {
                let mut state = history.lock().unwrap();
                state.network = peer_pool::generation();
                state.samples[0] = Some(Sample {
                    at: Instant::now(),
                    outcome: Outcome::Useful,
                    elapsed: Duration::from_millis(10),
                });
            }
            for reason in ["ready", "closed", "changed"] {
                let (send, receive) = oneshot::channel();
                let first = race(&history, Some(send), |i| async move {
                    assert_eq!(i, 0, "late announce after the startup ended");
                    Ok(batch())
                }).await?;
                assert_eq!(first, batch());
                let mut tail = receive.await?;
                let stop = CancellationToken::new();
                match reason {
                    "ready" => continue,
                    "closed" => stop.cancel(),
                    _ => tail.network = tail.network.wrapping_sub(1),
                }
                tail.resume = Instant::now();
                tail.deliver(&stop, |_| panic!("unexpected late peers")).await;
            }
            Ok(())
        }

        #[tokio::test]
        async fn slow_endpoint_does_not_hold_up_results_or_the_next_lookup() -> Result<()> {
            let history = Mutex::new(History::default());
            let first = race(&history, None, |i| async move {
                match i {
                    0 => std::future::pending().await,
                    1 => Ok(batch()),
                    _ => panic!("unnecessary third request"),
                }
            });
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(2), first).await??,
                batch()
            );
            let next = race(&history, None, |i| {
                assert_eq!(i, 1, "only the recent winner should be needed");
                std::future::ready(Ok(batch()))
            })
            .await?;
            assert_eq!(next, batch());
            Ok(())
        }

        #[tokio::test]
        async fn stalled_winner_is_hedged_and_empty_differs_from_failure() -> Result<()> {
            let history = Mutex::new(History::default());
            {
                let mut state = history.lock().unwrap();
                state.network = peer_pool::generation();
                state.samples[2] = Some(Sample {
                    at: Instant::now() - Duration::from_millis(50),
                    outcome: Outcome::Useful,
                    elapsed: Duration::from_millis(25),
                });
            }
            let request = race(&history, None, |i| async move {
                match i {
                    2 => std::future::pending().await,
                    0 => anyhow::bail!("mock failure"),
                    _ => Ok(batch()),
                }
            });
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(2), request).await??,
                batch()
            );
            assert!(history.lock().unwrap().samples[2].is_none());
            let empty = race(&history, None, |i| async move {
                if i == 1 {
                    Ok(vec![])
                } else {
                    anyhow::bail!("mock failure")
                }
            })
            .await?;
            assert!(empty.is_empty());
            assert!(
                race(&history, None, |_| async { anyhow::bail!("mock failure") })
                    .await
                    .is_err()
            );
            Ok(())
        }

        #[test]
        fn recent_results_expire_and_are_scoped_to_the_network() {
            let mut history = History::default();
            let now = Instant::now();
            history.samples[2] = Some(Sample {
                at: now,
                outcome: Outcome::Useful,
                elapsed: Duration::from_millis(50),
            });
            assert_eq!(history.plan(0, now), ([2, 0, 1], 1));
            assert_eq!(history.plan(0, now + MAX_AGE), ([0, 1, 2], 2));
            assert_eq!(history.plan(1, now), ([0, 1, 2], 2));
            assert!(history.samples.iter().all(Option::is_none));
        }
    }
}

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
mod supplemental {
    use super::{MAX_PEERS, TrackerTail, TrackersUnavailable, trackers::peers};
    use crate::{
        Transfer, dual_stack,
        manifest::{self, MagnetInput, Video},
        peer_pool, prioritized_peers,
        recovery::HttpsLookup,
    };
    use anyhow::Result;
    use librqbit::{ManagedTorrent, Session, dht::Id20};
    use serde_json::json;
    use tokio::sync::oneshot;
    use std::{
        net::SocketAddr,
        path::Path,
        sync::{Arc, Mutex},
        time::{Duration, Instant},
    };

    const FAILED_HTTPS_GAP: Duration = Duration::from_secs(2);

    impl Transfer {
        pub(crate) async fn discover(
            &self,
            hash: Id20,
            auto_playback: bool,
            retry_during_metadata: bool,
            timing: &Mutex<HttpsLookup>,
            tail: Option<oneshot::Sender<TrackerTail>>,
        ) -> Option<Vec<SocketAddr>> {
            let left = {
                let mut state = self.state.lock().unwrap();
                state["discovery"] = json!("https");
                state["bytes"].as_u64().unwrap_or(1)
            };
            let network = peer_pool::generation();
            timing.lock().unwrap().first = Some((Instant::now(), network));
            let result = peers(&hash.0, left, auto_playback, auto_playback, tail).await;
            let changed = network != peer_pool::generation();
            if changed
                || result
                    .as_ref()
                    .is_err_and(|error| error.is::<TrackersUnavailable>())
            {
                timing.lock().unwrap().failed = true;
                if retry_during_metadata {
                    return self.retry_discovery(hash, timing).await;
                }
                if changed {
                    self.state.lock().unwrap()["discovery"] = json!("unavailable");
                    return None;
                }
            }
            self.finish_discovery(result, "unavailable")
        }

        pub(crate) async fn retry_discovery(
            &self,
            hash: Id20,
            timing: &Mutex<HttpsLookup>,
        ) -> Option<Vec<SocketAddr>> {
            self.retry_discovery_with(timing, async {
                let left = self.state.lock().unwrap()["bytes"].as_u64().unwrap_or(1);
                peers(&hash.0, left, true, false, None).await
            })
            .await
        }

        async fn retry_discovery_with(
            &self,
            timing: &Mutex<HttpsLookup>,
            query: impl Future<Output = Result<Vec<SocketAddr>>>,
        ) -> Option<Vec<SocketAddr>> {
            let (started, initial) = {
                let timing = timing.lock().unwrap();
                if !timing.failed || timing.recovery.is_some() {
                    return None;
                }
                timing.first.unwrap()
            };
            self.state.lock().unwrap()["discovery"] = json!("retryPending");
            if initial == peer_pool::generation() {
                tokio::select! {
                    biased;
                    _ = self.stop.cancelled() => return None,
                    _ = tokio::time::sleep_until((started + FAILED_HTTPS_GAP).into()) => {}
                }
            }
            if self.stop.is_cancelled() {
                return None;
            }
            // A network switch invalidates the old answers, not the one
            // remaining retry. Re-resolve on the current network only.
            let generation = peer_pool::generation();
            timing.lock().unwrap().recovery = Some(Instant::now());
            self.state.lock().unwrap()["discovery"] = json!("retrying");
            let result = query.await;
            if generation != peer_pool::generation() {
                self.state.lock().unwrap()["discovery"] = json!("unavailable");
                return None;
            }
            self.finish_discovery(result, "exhausted")
        }

        fn finish_discovery(
            &self,
            result: Result<Vec<SocketAddr>>,
            failure: &'static str,
        ) -> Option<Vec<SocketAddr>> {
            let mut state = self.state.lock().unwrap();
            state.as_object_mut().unwrap().remove("discoveryIssues");
            match result {
                Ok(peers) if !peers.is_empty() => {
                    state["discovery"] = json!("peers");
                    Some(peers)
                }
                Ok(_) => {
                    state["discovery"] = json!("empty");
                    None
                }
                Err(error) => {
                    if let Some(unavailable) = error.downcast_ref::<TrackersUnavailable>() {
                        state["discoveryIssues"] = json!(unavailable.0);
                    }
                    state["discovery"] = json!(failure);
                    None
                }
            }
        }

        pub(crate) async fn metadata_with_discovery(
            &self,
            session: &Arc<Session>,
            input: &MagnetInput,
            fetch: impl Future<Output = Result<(Vec<u8>, Vec<SocketAddr>)>>,
            lookup: &mut Option<impl Future<Output = Option<Vec<SocketAddr>>> + Unpin>,
            auto_playback: bool,
            pending: Option<manifest::PendingDirectory>,
        ) -> Result<(Vec<u8>, Vec<SocketAddr>)> {
            // A directory reply can win even after the HTTPS peer list has
            // arrived. Keep those addresses for the video in that case.
            let mut sources = vec![];
            let peers = async {
                let Some(extras) = lookup.as_mut() else {
                    return fetch.await;
                };
                tokio::pin!(fetch);
                let (batch, primary_error) = {
                    let fallback = async {
                        if !auto_playback {
                            tokio::time::sleep(Duration::from_secs(2)).await;
                        }
                        extras.await
                    };
                    tokio::pin!(fallback);
                    tokio::select! {
                        biased;
                        result = &mut fetch => match result {
                            Ok(meta) => return Ok(meta),
                            Err(error) if auto_playback => (fallback.await, Some(error)),
                            Err(error) => return Err(error),
                        },
                        peers = &mut fallback => (peers, None),
                    }
                };
                *lookup = None;
                let Some(batch) = batch else {
                    return match primary_error {
                        Some(error) => Err(error),
                        None => fetch.await,
                    };
                };
                sources = batch;
                let alternate = manifest::fetch(session, input, sources.clone());
                if primary_error.is_some() {
                    return alternate.await;
                }
                tokio::pin!(alternate);
                tokio::select! {
                    result = &mut alternate => match result { Ok(meta) => Ok(meta), Err(_) => fetch.await },
                    result = &mut fetch => match result { Ok(meta) => Ok(meta), Err(_) => alternate.await },
                }
            };
            let (data, seen) = manifest::with_directory(pending, peers).await?;
            Ok((data, prioritized_peers(sources, seen)))
        }

        pub(crate) async fn head_with_discovery(
            &self,
            torrent: &Arc<ManagedTorrent>,
            video: &Video,
            discover: Option<impl Future<Output = Option<Vec<SocketAddr>>>>,
            tail: Option<oneshot::Receiver<TrackerTail>>,
            folder: &Path,
            auto_playback: bool,
        ) -> Result<Arc<ManagedTorrent>> {
            let read = self.prepare(torrent, video, folder);
            if discover.is_none() && tail.is_none() {
                read.await?;
                return Ok(torrent.clone());
            }
            tokio::pin!(read);
            let first = async {
                let discover = discover?;
                // Auto may have a cached manifest but zero peers. Start the
                // same lookup immediately, or resume it from the metadata race.
                if !auto_playback && self.state.lock().unwrap()["discovery"] != "https" {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    if torrent
                        .stats()
                        .live
                        .is_some_and(|s| s.snapshot.peer_stats.seen != 0)
                    {
                        tokio::time::sleep(Duration::from_secs(6)).await;
                    }
                    if torrent
                        .stats()
                        .live
                        .is_some_and(|s| s.snapshot.fetched_bytes != 0)
                    {
                        return None;
                    }
                }
                discover.await
            };
            // Preserve the reader, downloaded blocks and existing peer queue.
            let append = |peers: Vec<SocketAddr>, limit: usize| {
                let live = torrent.live()?;
                let mut added = 0;
                for address in peers {
                    if self.stop.is_cancelled() || added == limit {
                        break;
                    }
                    if !dual_stack::public_peer(address)
                        && !(cfg!(test) && address.ip().is_loopback() && address.port() != 0)
                    {
                        continue;
                    }
                    match live.add_peer_if_not_seen(address) {
                        Ok(true) => added += 1,
                        Ok(false) => continue,
                        Err(_) => return None,
                    }
                }
                Some(added)
            };
            let supply = async {
                if let Some(peers) = first.await && append(peers, MAX_PEERS).is_none() {
                    return;
                }
                // Metadata may have already consumed the first batch. Only
                // the verified header ends the grace period early, not bytes
                // from a slow peer or verification of a different piece.
                let Some(tail) = tail else { return };
                if !auto_playback || self.quota.is_some()
                    || !torrent.live().is_some_and(|live| !live.info().private)
                {
                    return;
                }
                let Ok(tail) = tail.await else { return };
                let mut count = 0;
                tail.deliver(&self.stop, |peers| {
                    let Some(added) = append(peers, MAX_PEERS - count) else { return false };
                    if added != 0 {
                        count += added;
                        self.state.lock().unwrap()["startupPeers"] = json!(count);
                    }
                    count < MAX_PEERS
                }).await;
            };
            tokio::select! {
                biased;
                result = &mut read => result?,
                _ = supply => read.await?,
            }
            Ok(torrent.clone())
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn failed_lookup_only_exposes_safe_categories_and_success_clears_them() {
            let transfer = crate::tests::test_transfer();
            transfer.finish_discovery(
                Err(TrackersUnavailable(vec!["dns", "http"]).into()), "exhausted",
            );
            assert_eq!(transfer.state.lock().unwrap()["discoveryIssues"], json!(["dns", "http"]));
            transfer.finish_discovery(Ok(vec![]), "unavailable");
            assert!(transfer.state.lock().unwrap()["discoveryIssues"].is_null());
        }

        #[tokio::test]
        async fn startup_uses_one_recovery_opportunity_only_after_a_failed_lookup() {
            let transfer = crate::tests::test_transfer();
            let timing = Mutex::new(HttpsLookup {
                first: Some((Instant::now() - FAILED_HTTPS_GAP, peer_pool::generation())),
                ..Default::default()
            });
            let unexpected = || async { panic!("must not send a second lookup") };
            assert!(
                transfer
                    .retry_discovery_with(&timing, unexpected())
                    .await
                    .is_none()
            );
            timing.lock().unwrap().failed = true;
            let failed = async {
                assert_eq!(transfer.state.lock().unwrap()["discovery"], "retrying");
                anyhow::bail!("mock recovery tracker failure")
            };
            assert!(
                transfer
                    .retry_discovery_with(&timing, failed)
                    .await
                    .is_none()
            );
            assert_eq!(transfer.state.lock().unwrap()["discovery"], "exhausted");
            assert!(timing.lock().unwrap().recovery.is_some());
            assert!(
                transfer
                    .retry_discovery_with(&timing, unexpected())
                    .await
                    .is_none()
            );
        }

        #[tokio::test]
        async fn switched_network_gets_one_fresh_lookup_without_the_old_backoff() {
            let transfer = crate::tests::test_transfer();
            let timing = Mutex::new(HttpsLookup {
                first: Some((Instant::now(), peer_pool::generation().wrapping_sub(1))),
                failed: true,
                ..Default::default()
            });
            let fresh = vec!["8.8.8.8:443".parse().unwrap()];
            let result = tokio::time::timeout(
                Duration::from_millis(250),
                transfer.retry_discovery_with(&timing, async { Ok(fresh.clone()) }),
            )
            .await
            .unwrap();
            assert_eq!(result, Some(fresh));
            assert_eq!(transfer.state.lock().unwrap()["discovery"], "peers");
            assert!(
                transfer
                    .retry_discovery_with(&timing, async {
                        panic!("must not reuse the recovery budget")
                    })
                    .await
                    .is_none()
            );
        }

        #[tokio::test]
        async fn stopping_before_the_startup_retry_keeps_the_recovery_budget() {
            let transfer = crate::tests::test_transfer();
            let timing = Mutex::new(HttpsLookup {
                first: Some((Instant::now(), peer_pool::generation())),
                failed: true,
                ..Default::default()
            });
            let query = async { panic!("the lookup was cancelled before transmission") };
            let stop = async {
                assert_eq!(transfer.state.lock().unwrap()["discovery"], "retryPending");
                transfer.stop.cancel();
            };
            let (peers, ()) =
                tokio::join!(biased; transfer.retry_discovery_with(&timing, query), stop);
            assert!(peers.is_none());
            assert!(timing.lock().unwrap().recovery.is_none());
        }
    }
}

pub fn compact(data: &[u8], ipv6: bool) -> Result<Vec<SocketAddr>> {
    ensure!(data.len() <= 16 << 10, "BT 节点列表过大");
    let data = data.trim_ascii_end();
    crate::manifest::validate_encoding(data)?;
    let BencodeValue::Dict(values) = dyn_from_bytes::<ByteBuf>(data)? else {
        anyhow::bail!("BT 节点列表格式异常")
    };
    ensure!(
        !values.contains_key(&ByteBuf(b"failure reason")),
        togata_stream::mobile::TrackerIssue("rejected")
    );
    let mut result = Vec::new();
    let mut found = false;
    for (key, width) in [(b"peers".as_slice(), 4), (b"peers6".as_slice(), 16)] {
        let Some(value) = values.get(&ByteBuf(key)) else {
            continue;
        };
        found = true;
        // compact=1 is a preference. A tracker may still return the BEP 3
        // dictionary list. Never resolve a hostname supplied by a tracker.
        if let BencodeValue::List(entries) = value {
            for entry in entries {
                let BencodeValue::Dict(fields) = entry else {
                    anyhow::bail!("BT 节点条目无效");
                };
                let (Some(BencodeValue::Bytes(ip)), Some(BencodeValue::Integer(port))) =
                    (fields.get(&ByteBuf(b"ip")), fields.get(&ByteBuf(b"port")))
                else {
                    anyhow::bail!("BT 节点缺少地址或端口");
                };
                let Ok(ip) = std::str::from_utf8(&ip.0).unwrap_or_default().parse::<IpAddr>() else {
                    continue;
                };
                let Ok(port) = u16::try_from(*port) else { continue };
                if width == 4 || ip.is_ipv6() {
                    result.push(SocketAddr::new(ip, port));
                }
            }
            continue;
        }
        let BencodeValue::Bytes(bytes) = value else {
            anyhow::bail!("BT 节点列表格式不支持")
        };
        ensure!(bytes.0.len() % (width + 2) == 0, "BT 节点地址不完整");
        for pair in bytes.0.chunks_exact(width + 2) {
            let ip = match width {
                4 => IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(&pair[..width])?)),
                _ => IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(&pair[..width])?)),
            };
            let port = u16::from_be_bytes([pair[width], pair[width + 1]]);
            result.push(SocketAddr::new(ip, port));
        }
    }
    ensure!(found, "BT Tracker 没有返回列表");
    // A private local v6 source must not hide the only public remote peers.
    if !ipv6 && result.iter().any(|a| a.is_ipv4() && crate::dual_stack::public_peer(*a)) {
        result.retain(SocketAddr::is_ipv4);
    }
    Ok(crate::dual_stack::balanced(result, MAX_PEERS))
}

#[test]
fn tracker_accepts_dictionary_peers_without_relaxing_address_or_envelope_checks() -> Result<()> {
    let reply = b"d5:peersld2:ip7:8.8.8.84:porti6881eed2:ip9:127.0.0.14:porti80eed2:ip9:localhost4:porti80eed2:ip7:8.8.8.84:porti99999eeee\r\n";
    assert_eq!(compact(reply, true)?, ["8.8.8.8:6881".parse()?]);
    assert!(compact(b"d5:peerslee", true)?.is_empty());
    assert!(compact(b"d5:peersleeX", true).is_err());
    assert!(compact(b"d5:peersle5:peers0:e", true).is_err());
    assert!(compact(b"d5:peersld2:ip7:8.8.8.8eee", true).is_err());
    assert!(compact(b"d14:failure reason6:deniede", true).unwrap_err()
        .is::<togata_stream::mobile::TrackerIssue>());
    Ok(())
}

#[test]
fn compact_keeps_ipv6_slots_only_when_the_route_is_usable() -> Result<()> {
    let mut reply = format!("d5:peers{}:", MAX_PEERS * 6).into_bytes();
    for port in 1..=MAX_PEERS as u16 {
        reply.extend_from_slice(&[8, 8, 8, 8]);
        reply.extend_from_slice(&port.to_be_bytes());
    }
    let ipv6 = "2606:4700:4700::1111".parse::<Ipv6Addr>()?.octets();
    reply.extend_from_slice(format!("6:peers6{}:", MAX_PEERS * 18).as_bytes());
    for port in 1..=MAX_PEERS as u16 {
        reply.extend_from_slice(&ipv6);
        reply.extend_from_slice(&port.to_be_bytes());
    }
    reply.push(b'e');
    let peers = compact(&reply, true)?;
    assert_eq!(peers.len(), MAX_PEERS);
    assert_eq!(
        peers.iter().filter(|addr| addr.is_ipv6()).count(),
        MAX_PEERS / 2
    );
    let with_ipv4_only = compact(&reply, false)?;
    assert_eq!(with_ipv4_only.len(), MAX_PEERS);
    assert!(with_ipv4_only.iter().all(SocketAddr::is_ipv4));
    let mut v6_only = b"d5:peers6:".to_vec();
    v6_only.extend_from_slice(&[127, 0, 0, 1, 0, 80]);
    v6_only.extend_from_slice(b"6:peers618:");
    v6_only.extend_from_slice(&ipv6);
    v6_only.extend_from_slice(&[0, 80, b'e']);
    assert_eq!(
        compact(&v6_only, false)?,
        ["[2606:4700:4700::1111]:80".parse()?]
    );
    for route in [true, false] {
        assert!(compact(b"d5:peers0:6:peers61:xe", route).is_err());
    }
    Ok(())
}
