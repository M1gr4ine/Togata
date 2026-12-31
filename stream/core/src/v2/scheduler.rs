//! One owner for playback demand, live sockets and verified publication.
//! All network futures are polled here. Dropping the driver, a stale range
//! or a losing copy closes the corresponding socket, including partial frames.
use super::{Cache, Layout, Peer, Pool, Request, merkle::Window};
use anyhow::{Context, Result, ensure};
use futures_util::{
    FutureExt, StreamExt,
    future::{BoxFuture, select_all},
    stream::FuturesUnordered,
};
use serde_json::json;
use std::{
    collections::{HashSet, VecDeque},
    net::SocketAddr,
    ops::Range,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio::{
    sync::mpsc,
    time::{Instant, timeout},
};

const MAX_PEERS: usize = 6;
const BUFFER_BYTES: usize = 64 << 20;
const MAX_ATTEMPTS: usize = 4;
const RECONNECT_MS: [u64; 3] = [200, 800, 2400];

// Predict four seconds of sequential demand from actual playback reads.
// Reset on a jump, bound both speculative bytes and per-tick scheduling work.
#[derive(Default)]
struct Playback {
    sample: Option<(Instant, u64)>,
    last: u64,
    ahead: u64,
}

impl Playback {
    fn range(
        &mut self,
        request: &Request,
        layout: &Layout,
        probe: bool,
        now: Instant,
    ) -> Range<u32> {
        let index = request.index;
        if probe || !request.playback {
            return index..index + 1;
        }
        let offset = request.offset;
        if let Some((start, base)) = self.sample
            && offset >= self.last
            && offset - self.last <= 128 << 10
        {
            let elapsed = now.duration_since(start);
            if elapsed >= Duration::from_millis(300) {
                let target = ((offset - base) as f64 * 4.0 / elapsed.as_secs_f64()) as u64;
                self.ahead = (self.ahead + target.clamp(1 << 20, 16 << 20)) / 2;
                self.sample = Some((now, offset));
            }
        } else {
            self.ahead = 2 << 20;
            self.sample = Some((now, offset));
        }
        self.last = offset;
        let pieces = self.ahead.div_ceil(u64::from(layout.piece)).min(128) as u32;
        index..layout.count.min(index + 1 + pieces)
    }
}

struct Demand {
    done: tokio::sync::oneshot::Sender<()>,
    since: Instant,
    attempts: usize,
    raced: bool,
    web_tried: bool,
}

type Outcome = (Option<Peer>, Result<Vec<u8>>);
type Dial = BoxFuture<'static, Result<Peer>>;

struct Retry {
    address: SocketAddr,
    attempt: usize,
    after: Instant,
}

struct Job {
    index: u32,
    address: Option<SocketAddr>,
    received: Arc<AtomicBool>,
    task: BoxFuture<'static, Outcome>,
}

async fn next_job(jobs: &mut [Job]) -> (usize, Outcome) {
    let (outcome, position, _) = select_all(jobs.iter_mut().map(|job| &mut job.task)).await;
    (position, outcome)
}

pub(super) struct Download {
    pool: Pool,
    layout: Arc<Layout>,
    cache: Arc<Cache>,
    proofs: Arc<Mutex<Window>>,
    playback: Playback,
    range: Range<u32>,
    demand: Option<Demand>,
    // Do not retry a failed speculative piece until it becomes a real read.
    skipped: HashSet<u32>,
    limit: usize,
    dialing: FuturesUnordered<Dial>,
    retries: Vec<Retry>,
    reconnect: Option<(Retry, Dial)>,
    idle: VecDeque<Peer>,
    jobs: Vec<Job>,
    web_gate: Arc<tokio::sync::Mutex<()>>,
}

impl Download {
    pub(super) fn new(pool: Pool, layout: Layout, cache: Arc<Cache>) -> Self {
        let limit = if pool.transfer.quota.is_some() {
            1
        } else {
            (BUFFER_BYTES / layout.piece as usize).clamp(1, MAX_PEERS)
        };
        Self {
            pool,
            layout: Arc::new(layout),
            cache,
            proofs: Default::default(),
            playback: Playback::default(),
            range: 0..0,
            demand: None,
            skipped: HashSet::new(),
            limit,
            dialing: FuturesUnordered::new(),
            retries: Vec::new(),
            reconnect: None,
            idle: VecDeque::new(),
            jobs: vec![],
            web_gate: Default::default(),
        }
    }

    fn cancel(&mut self, position: usize) {
        if let Some(address) = self.jobs.swap_remove(position).address {
            // A half-read socket cannot be reused, but its address is valid.
            self.pool.candidates.push_back(address);
        }
    }

    fn request(&mut self, request: Request) {
        if request.done.is_closed() {
            return;
        }
        // A replacement GET within the same piece keeps its progress,
        // original hedge deadline and remaining attempt budget.
        if self.range.start == request.index
            && let Some(demand) = &mut self.demand
        {
            demand.done = request.done;
            return;
        }
        if self.range.start != request.index {
            self.stop_reconnect();
        }
        let probe = self.pool.transfer.quota.is_some();
        let now = Instant::now();
        self.range = self.playback.range(&request, &self.layout, probe, now);
        self.skipped
            .retain(|i| self.range.contains(i) && *i != request.index);
        for pos in (0..self.jobs.len()).rev() {
            let job = &self.jobs[pos];
            if !self.range.contains(&job.index)
                || (job.address.is_none() && job.index != request.index)
            {
                self.cancel(pos);
            }
        }
        let mut active = self.jobs.iter().filter(|job| job.index == request.index);
        let attempts = active.clone().count();
        self.demand = Some(Demand {
            done: request.done,
            since: now,
            attempts,
            raced: attempts > 1,
            web_tried: active.any(|job| job.address.is_none()),
        });
    }

    fn retry_later(&mut self, address: SocketAddr, previous: Option<usize>, error: &anyhow::Error) {
        let Some(previous) = previous else { return };
        let Some(&delay) = RECONNECT_MS.get(previous) else {
            return;
        };
        if !error.is::<std::io::Error>() && !error.is::<tokio::time::error::Elapsed>() {
            return;
        }
        // Discovery deliberately deduplicates endpoints for the whole session.
        // Keep a small, separate list of proven peers lost to transport errors.
        if self.retries.len() + usize::from(self.reconnect.is_some()) >= MAX_PEERS {
            self.retries.remove(0);
        }
        self.retries.push(Retry {
            address,
            attempt: previous + 1,
            after: Instant::now() + Duration::from_millis(delay),
        });
    }

    fn stop_reconnect(&mut self) {
        if let Some((retry, _)) = self.reconnect.take() {
            // Dropping the future closes a partial handshake. A later read
            // can still use this endpoint, without a background retry timer.
            self.retries.push(retry);
        }
    }

    fn connect(&self, address: SocketAddr) -> Dial {
        Peer::connect(
            self.pool.transfer.clone(),
            self.pool.session.clone(),
            address,
            self.pool.wire,
            self.pool.peer_id,
            false,
        )
        .boxed()
    }

    fn dial(&mut self, target: usize) {
        let busy = self.jobs.iter().filter(|job| job.address.is_some()).count();
        if self.demand.is_none() {
            self.stop_reconnect();
        } else if self.reconnect.is_none()
            && self.idle.is_empty()
            && !self
                .jobs
                .iter()
                .any(|job| job.index == self.range.start && job.address.is_some())
            && self.dialing.len() + busy < target
            && let Some(pos) = self.retries.iter().position(|r| r.after <= Instant::now())
        {
            let retry = self.retries.remove(pos);
            let dial = self.connect(retry.address);
            self.reconnect = Some((retry, dial));
        }
        let busy = busy + usize::from(self.reconnect.is_some());
        while self.idle.len() + busy + self.dialing.len() < target {
            let Some(address) = self.pool.candidates.pop_front() else {
                break;
            };
            self.dialing.push(self.connect(address));
        }
        let mut state = self.pool.transfer.state.lock().unwrap();
        state["connecting"] = json!(self.dialing.len() + usize::from(self.reconnect.is_some()));
        let serving = self
            .jobs
            .iter()
            .filter(|job| job.index == self.range.start && job.address.is_some())
            .count();
        if self.demand.is_some() && serving > 0 && self.pool.transfer.quota.is_none() {
            state["priorityPeers"] = json!(serving);
        } else {
            state.as_object_mut().unwrap().remove("priorityPeers");
        }
        let recovery = if self.demand.is_none() || self.playback.sample.is_none() {
            None
        } else if self.reconnect.is_some() {
            Some("reconnecting")
        } else if self.idle.is_empty() && self.jobs.is_empty() {
            Some(if self.retries.is_empty() {
                "searching"
            } else {
                "waiting"
            })
        } else {
            None
        };
        if let Some(status) = recovery {
            state["recovery"] = json!(status);
        } else {
            state.as_object_mut().unwrap().remove("recovery");
        }
    }

    fn start_peer(&mut self, index: u32, mut peer: Peer) {
        let layout = self.layout.clone();
        let proofs = self.proofs.clone();
        let address = Some(peer.address);
        let received = Arc::new(AtomicBool::new(false));
        let progress = received.clone();
        let task = async move {
            let result = timeout(
                Duration::from_secs(65),
                peer.download(layout, &proofs, index, &progress),
            )
            .await
            .context("V2 分片接收超时")
            .and_then(|value| value);
            (Some(peer), result)
        }
        .boxed();
        self.jobs.push(Job {
            index,
            address,
            received,
            task,
        });
    }

    fn start_web(&mut self, index: u32) -> bool {
        let Some(seed) = self.pool.transfer.webseed.get().cloned() else {
            return false;
        };
        let layout = self.layout.clone();
        // A magnet's info dictionary authenticates the root only. A mirror
        // must wait for a real BEP 52 proof if the piece layer is absent.
        let Some(hash) = self.proofs.lock().unwrap().known(&layout, index) else {
            return false;
        };
        let gate = self.web_gate.clone();
        let fetch = async move {
            let guard = gate.lock_owned().await;
            let offset = u64::from(index) * u64::from(layout.piece);
            let data = seed.fetch(offset, layout.size(index)).await?;
            tokio::task::spawn_blocking(move || {
                // Keep source attribution unambiguous across a cancelled GET,
                // even if hashing on the blocking pool outlives its future.
                let _guard = guard;
                if let Err(error) = layout.verify(index, &data, hash) {
                    seed.reject(offset);
                    return Err(error);
                }
                Ok(data)
            })
            .await?
        };
        self.jobs.push(Job {
            index,
            address: None,
            received: Default::default(),
            task: async move { (None, fetch.await) }.boxed(),
        });
        true
    }

    // Only interrupt a speculative transfer if a seek or a slow critical
    // piece needs the slot. Prefer keeping the nearest future pieces.
    fn preempt(&mut self) {
        if let Some((pos, _)) = self
            .jobs
            .iter()
            .enumerate()
            .filter(|(_, job)| job.index != self.range.start)
            .max_by_key(|(_, job)| job.index)
        {
            self.cancel(pos);
        }
    }

    fn schedule(&mut self, discovery_done: bool) -> Result<()> {
        let focus = self.range.start;
        let (missing, next_ready) = {
            let ready = self.cache.ready.lock().unwrap();
            if ready.contains(&focus)
                && let Some(demand) = self.demand.take()
            {
                let _ = demand.done.send(());
            }
            let missing: Vec<_> = self
                .range
                .clone()
                .filter(|i| *i != focus && !ready.contains(i) && !self.skipped.contains(i))
                .filter(|i| !self.jobs.iter().any(|job| job.index == *i))
                .take(self.limit)
                .collect();
            (missing, ready.contains(&(focus + 1)))
        };
        let target = (self.jobs.len() + missing.len())
            .max(if self.demand.is_some() { self.limit } else { 0 })
            .min(self.limit);
        let mut standby = None;
        if let Some(mut demand) = self.demand.take() {
            let copies = self.jobs.iter().filter(|job| job.index == focus).count();
            let elapsed = demand.since.elapsed();
            let slow = elapsed >= Duration::from_millis(500);
            let can_race =
                copies == 1 && !demand.raced && self.limit > 1 && demand.attempts < MAX_ATTEMPTS;
            let silent = can_race
                && self.jobs.iter().any(|job| {
                    job.index == focus
                        && job.address.is_some()
                        && !job.received.load(Ordering::Relaxed)
                });
            let backup = self
                .idle
                .iter()
                .position(|peer| peer.may_supply(&self.layout, focus));
            // Give the primary two scheduler ticks to deliver its first
            // block. Never interrupt a busy peer or launch a mirror early.
            let race = can_race
                && (slow || (silent && backup.is_some() && elapsed >= Duration::from_millis(200)));
            if silent
                && !race
                && next_ready
                && let Some(pos) = backup
                && self.idle[pos].reconnects.is_some()
            {
                // Keep one proven supplier for the hole before fetching
                // more distant pieces. The remaining peers keep prefetching.
                standby = self.idle.remove(pos);
            }
            if copies == 0 || race {
                ensure!(demand.attempts < MAX_ATTEMPTS, "V2 分片接收或校验失败");
                let no_peer = self.idle.is_empty()
                    && self.dialing.is_empty()
                    && self.reconnect.is_none()
                    && self.pool.candidates.is_empty();
                if self.jobs.len() == self.limit || (no_peer && self.jobs.len() > copies) {
                    self.preempt();
                }
                let mirror = self.pool.transfer.quota.is_none()
                    && !demand.web_tried
                    && (slow || (copies == 0 && (demand.attempts > 0 || no_peer)))
                    && self.start_web(focus);
                if mirror {
                    demand.web_tried = true;
                } else if let Some(peer) = self.idle.remove(backup.unwrap_or(0)) {
                    self.start_peer(focus, peer);
                }
                if self.jobs.iter().filter(|job| job.index == focus).count() > copies {
                    demand.attempts += 1;
                    demand.raced |= race;
                }
                ensure!(
                    !discovery_done
                        || !self.dialing.is_empty()
                        || !self.jobs.is_empty()
                        || !self.pool.candidates.is_empty()
                        || self.reconnect.is_some()
                        || !self.retries.is_empty(),
                    "没有可用的 V2 节点或已验证分片"
                );
            }
            self.demand = Some(demand);
        }
        for index in missing {
            if self.jobs.len() >= self.limit {
                break;
            }
            let Some(peer) = self.idle.pop_front() else {
                break;
            };
            self.start_peer(index, peer);
        }
        if let Some(peer) = standby {
            self.idle.push_front(peer);
        }
        self.dial(target);
        Ok(())
    }

    async fn finish(&mut self, position: usize, (peer, result): Outcome) -> Result<()> {
        let job = self.jobs.swap_remove(position);
        let index = job.index;
        let data = match result {
            Ok(data) => data,
            Err(error) => {
                if let Some(peer) = peer {
                    self.retry_later(peer.address, peer.reconnects, &error);
                }
                if index != self.range.start {
                    self.skipped.insert(index);
                }
                return Ok(());
            }
        };
        if let Some(other) = self.jobs.iter().position(|job| job.index == index) {
            self.cancel(other);
        }
        let cache = self.cache.clone();
        let focus = self.range.start;
        let data_len = data.len();
        let count =
            tokio::task::spawn_blocking(move || cache.publish(index, &data, focus)).await??;
        let transfer = &self.pool.transfer;
        transfer.state.lock().unwrap()["verifiedPieces"] = json!(count);
        if let Some(mut peer) = peer {
            if transfer.quota.is_none() {
                peer.reconnects = Some(0);
            }
            let address = peer.address;
            if crate::dual_stack::public_peer(address)
                && let Some((_, source)) = transfer.recent.lock().unwrap().as_mut()
                && !source.peers.contains(&address)
            {
                if source.peers.len() == 6 {
                    source.peers.remove(0);
                }
                source.peers.push(address);
            }
            self.idle.push_front(peer);
        } else if let Some(seeds) = transfer.webseed.get() {
            seeds.accepted(data_len);
        }
        Ok(())
    }

    async fn abandon(&mut self, requests: &mut mpsc::Receiver<Request>) -> Result<()> {
        // A demuxer may replace an open-ended GET while the last blocks
        // are already arriving. Preserve a lone fast connection, but never
        // queue a seek behind a stalled range or start additional requests.
        if self.jobs.len() == 1 && self.jobs[0].address.is_some() && self.idle.is_empty() {
            tokio::select! {
                biased;
                Some(request) = requests.recv() => {
                    if !request.done.is_closed() {
                        self.request(request);
                        return Ok(());
                    }
                }
                (pos, outcome) = next_job(&mut self.jobs) => self.finish(pos, outcome).await?,
                _ = tokio::time::sleep(Duration::from_millis(120)) => {}
            }
        }
        self.demand = None;
        self.stop_reconnect();
        self.range = 0..0;
        while !self.jobs.is_empty() {
            self.cancel(0);
        }
        Ok(())
    }

    pub(super) async fn serve(mut self, mut requests: mpsc::Receiver<Request>) -> Result<()> {
        let mut discovery_done = false;
        let mut tick = tokio::time::interval(Duration::from_millis(100));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            self.schedule(discovery_done)?;
            tokio::select! {
                biased;
                request = requests.recv() => {
                    let Some(request) = request else { return Ok(()) };
                    self.request(request);
                }
                _ = async { self.demand.as_mut().unwrap().done.closed().await }, if self.demand.is_some() => {
                    self.abandon(&mut requests).await?;
                }
                Some(result) = self.dialing.next(), if !self.dialing.is_empty() => {
                    if let Ok(peer) = result {
                        self.idle.push_back(peer);
                    }
                }
                result = async { self.reconnect.as_mut().unwrap().1.as_mut().await }, if self.reconnect.is_some() => {
                    let (retry, _) = self.reconnect.take().unwrap();
                    match result {
                        Ok(mut peer) => {
                            peer.reconnects = Some(retry.attempt);
                            self.idle.push_front(peer);
                        }
                        Err(error) => self.retry_later(retry.address, Some(retry.attempt), &error),
                    }
                }
                (position, result) = next_job(&mut self.jobs), if !self.jobs.is_empty() => {
                    self.finish(position, result).await?;
                }
                // A proof can arrive in a running peer request after the
                // initial deadline. Never poll for a hedge on a probe.
                _ = tick.tick(), if self.demand.as_ref().is_some_and(|d| !d.raced || !self.retries.is_empty())
                    && self.pool.transfer.quota.is_none() => {}
                next = self.pool.discovered.recv(), if !discovery_done => {
                    match next {
                        Some(address) => self.pool.discover(address),
                        None => discovery_done = true,
                    }
                }
            }
        }
    }
}

impl Drop for Download {
    fn drop(&mut self) {
        let mut state = self.pool.transfer.state.lock().unwrap();
        state.as_object_mut().unwrap().remove("recovery");
        state.as_object_mut().unwrap().remove("priorityPeers");
        state["connecting"] = json!(0);
    }
}

#[cfg(test)]
#[test]
fn playback_window_follows_rate_resets_on_seek_and_stops_at_eof() {
    let mut playback = Playback::default();
    let layout = Layout {
        wire: Default::default(),
        root: [0; 32],
        first: 0,
        count: 2048,
        total: 2048,
        piece: 128 << 10,
        bytes: 256 << 20,
        layer: None,
        hybrid: None,
    };
    let start = Instant::now();
    let mut span = |index: u32, ms, probe, playing| {
        let request = Request {
            index,
            offset: u64::from(index) * u64::from(layout.piece),
            playback: playing,
            done: tokio::sync::oneshot::channel().0,
        };
        playback.range(&request, &layout, probe, start + Duration::from_millis(ms))
    };
    assert_eq!(span(0, 0, false, false), 0..1);
    assert_eq!(span(5, 0, true, true), 5..6);
    let initial = span(0, 0, false, true).len();
    for index in 1..12 {
        span(index, u64::from(index) * 25, false, true);
    }
    let fast = span(12, 300, false, true).len();
    assert!(fast > initial && fast <= 129);
    assert!(span(13, 1300, false, true).len() < fast);
    assert_eq!(span(300, 1301, false, true).len(), initial);
    assert_eq!(span(2047, 1400, false, true), 2047..2048);
}
