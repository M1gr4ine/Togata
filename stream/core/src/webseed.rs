//! Optional HTTP suppliers for BT pieces. The caller gates opt-in and probe
//! mode and verifies the returned bytes against the torrent's piece hashes.
mod http;
mod sources;

#[cfg(test)]
pub(crate) use http::test_source;
#[cfg(test)]
mod tests;

use anyhow::{Result, anyhow};
use futures_util::{StreamExt, stream::FuturesUnordered};
use serde_json::{Value, json};
use sources::{Layout, Source, Span};
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{sync::Semaphore, time::timeout};
use tokio_util::sync::CancellationToken;

pub(crate) struct WebSeeds {
    direct: Mutex<(u64, reqwest::Client)>,
    sources: Vec<Source>,
    layout: Layout,
    state: Mutex<State>,
    requests: Semaphore,
    memory: Semaphore,
    stop: CancellationToken,
}

#[derive(Default)]
struct Score {
    active: u32,
    speed: u64,
    failures: u32,
    retry_at: Option<Instant>,
}

struct State {
    scores: Vec<Score>,
    // Callers coalesce the same offset through validation. Keep provenance
    // bounded even when successful deliveries never need a reject callback.
    recent: VecDeque<(u64, usize)>,
    bytes: u64,
    verified: u64,
    route: Option<&'static str>,
    attempts: u64,
    last_error: Option<http::Failure>,
    started: Instant,
    samples: VecDeque<(Instant, u64)>,
}

impl State {
    fn record(&mut self, index: usize, offset: u64, size: u64, elapsed: Duration) {
        let score = &mut self.scores[index];
        let speed = (size as f64 / elapsed.as_secs_f64().max(0.001)) as u64;
        score.speed = if score.speed == 0 {
            speed
        } else {
            (score.speed * 3 + speed) / 4
        };
        score.failures = score.failures.saturating_sub(1);
        score.retry_at = None;
        if self.recent.len() == 256 {
            self.recent.pop_front();
        }
        self.recent.push_back((offset, index));
        self.bytes += size;
        let now = Instant::now();
        self.prune(now);
        if let Some((time, n)) = self.samples.back_mut()
            && now.duration_since(*time) < Duration::from_millis(100)
        {
            *n += size;
        } else {
            self.samples.push_back((now, size));
        }
    }

    fn prune(&mut self, now: Instant) {
        while self
            .samples
            .front()
            .is_some_and(|(t, _)| now.duration_since(*t) >= Duration::from_secs(3))
        {
            self.samples.pop_front();
        }
    }
}

pub(crate) fn from_sources(
    raw: &[u8],
    input: &str,
    video: &crate::manifest::Video,
    extra: &[String],
    stop: CancellationToken,
) -> Option<Arc<WebSeeds>> {
    if stop.is_cancelled() {
        return None;
    }
    let (layout, sources) = sources::parse(raw, input, video, extra)?;
    let scores = (0..sources.len()).map(|_| Score::default()).collect();
    Some(Arc::new(WebSeeds {
        direct: Mutex::new((crate::peer_pool::generation(), http::client()?)),
        layout,
        sources,
        state: Mutex::new(State {
            scores,
            recent: VecDeque::new(),
            bytes: 0,
            verified: 0,
            route: None,
            attempts: 0,
            last_error: None,
            started: Instant::now(),
            samples: VecDeque::new(),
        }),
        requests: Semaphore::new(6),
        memory: Semaphore::new(64),
        stop,
    }))
}

// Dropping a seek race must release the source's load as well as HTTP slots.
struct Attempt<'a> {
    seeds: &'a WebSeeds,
    index: usize,
}

impl Drop for Attempt<'_> {
    fn drop(&mut self) {
        self.seeds.state.lock().unwrap().scores[self.index].active -= 1;
    }
}

impl WebSeeds {
    // Count only pieces that won the race, passed verification and were
    // published. This can include padding in a multi-file boundary piece.
    pub(crate) fn accepted(&self, len: usize) {
        self.state.lock().unwrap().verified += len as u64;
    }

    pub(crate) fn stats(&self) -> Value {
        let mut state = self.state.lock().unwrap();
        let now = Instant::now();
        state.prune(now);
        let bytes: u64 = state.samples.iter().map(|(_, n)| n).sum();
        let seconds = now
            .duration_since(state.started)
            .as_secs_f64()
            .clamp(1.0, 3.0);
        // These are HTTP deliveries, not a second count of verified BT bytes.
        json!({
            "webSeedBytes": state.bytes,
            "webSeedVerifiedBytes": state.verified,
            "webSeedRoute": state.route,
            "webSeedRate": (bytes as f64 / seconds) as u64,
            "webSeedCount": self.sources.len(),
            "webSeedAttempts": state.attempts,
            "webSeedLastError": state.last_error,
        })
    }

    pub(crate) fn reject(&self, offset: u64) {
        let mut state = self.state.lock().unwrap();
        state.last_error = Some(http::Failure::Hash);
        if let Some(&(_, index)) = state.recent.iter().rev().find(|(pos, _)| *pos == offset) {
            self.sources[index].rejected.cancel();
        }
    }

    pub(crate) async fn fetch(&self, offset: u64, len: usize) -> Result<Vec<u8>> {
        self.fetch_range(i64::try_from(offset)?, len, false).await
    }

    pub(crate) async fn fetch_piece(&self, video_offset: i64, len: usize) -> Result<Vec<u8>> {
        self.fetch_range(video_offset, len, true).await
    }

    async fn fetch_range(&self, offset: i64, len: usize, piece: bool) -> Result<Vec<u8>> {
        let spans = self
            .layout
            .spans(offset, len, piece)
            .ok_or_else(|| anyhow!("WebSeed 无法映射此分片"))?;
        tokio::select! {
            biased;
            _ = self.stop.cancelled() => Err(anyhow!("WebSeed 已取消")),
            bytes = self.download(&spans, offset.max(0) as u64, len) => {
                bytes.ok_or_else(|| anyhow!("WebSeed 暂无可用来源"))
            }
        }
    }

    fn choose(&self, tree: bool, attempted: &[usize]) -> Option<Attempt<'_>> {
        let mut state = self.state.lock().unwrap();
        let now = Instant::now();
        // Give fresh sources a trial, then compare EWMA throughput adjusted
        // for recent failures and outstanding requests. Preserve order on ties.
        let best = state
            .scores
            .iter()
            .map(|s| s.speed)
            .max()
            .filter(|&rate| rate > 0)
            .unwrap_or(1 << 20);
        let (index, _) = state
            .scores
            .iter()
            .enumerate()
            .rev()
            .filter(|(i, s)| {
                !attempted.contains(i)
                    && (!tree || self.sources[*i].base.is_some())
                    && !self.sources[*i].rejected.is_cancelled()
                    && s.retry_at.is_none_or(|time| time <= now)
            })
            .max_by_key(|(_, s)| {
                let rate = if s.speed == 0 { best + 1 } else { s.speed };
                rate / u64::from((1 + s.active) * (1 + s.failures))
            })?;
        state.scores[index].active += 1;
        Some(Attempt { seeds: self, index })
    }

    async fn download(&self, spans: &[Span<'_>], offset: u64, len: usize) -> Option<Vec<u8>> {
        let mib = len.div_ceil(1 << 20) as u32;
        let _memory = self.memory.acquire_many(mib).await.ok()?;
        let deadline = Duration::from_secs(8 + u64::from(mib));
        let mut attempted = Vec::with_capacity(3);
        for _ in 0..3 {
            let attempt = self.choose(spans.len() > 1, &attempted)?;
            let index = attempt.index;
            attempted.push(index);
            let source = &self.sources[index];
            let started = Instant::now();
            let result = tokio::select! {
                biased;
                _ = source.rejected.cancelled() => continue,
                result = timeout(deadline, self.read(source, spans, len)) => result,
            };
            let mut state = self.state.lock().unwrap();
            if source.rejected.is_cancelled() {
                continue;
            }
            if result.is_err() {
                state.last_error = Some(http::Failure::Timeout);
            }
            if let Ok(Some(data)) = result {
                let bytes = spans
                    .iter()
                    .filter(|s| !s.file.padding)
                    .map(|s| s.len as u64)
                    .sum();
                state.record(index, offset, bytes, started.elapsed());
                return Some(data);
            }
            let score = &mut state.scores[index];
            score.failures = (score.failures + 1).min(6);
            score.retry_at = Some(Instant::now() + Duration::from_secs(1 << (score.failures - 1)));
        }
        None
    }

    async fn read(&self, source: &Source, spans: &[Span<'_>], len: usize) -> Option<Vec<u8>> {
        let mut data = vec![0; len];
        if let [span] = spans {
            self.part(source, span, &mut data).await?;
            return Some(data);
        }
        // Fetch the adjacent files in parallel into disjoint slices of the
        // same allocation. Only explicit BEP 47 padding remains zero-filled.
        let mut remaining = data.as_mut_slice();
        let mut parts = FuturesUnordered::new();
        for span in spans {
            let (part, rest) = remaining.split_at_mut_checked(span.len)?;
            remaining = rest;
            if !span.file.padding {
                parts.push(self.part(source, span, part));
            }
        }
        if !remaining.is_empty() {
            return None;
        }
        while let Some(part) = parts.next().await {
            part?;
        }
        drop(parts);
        Some(data)
    }

    async fn part(&self, source: &Source, span: &Span<'_>, data: &mut [u8]) -> Option<()> {
        let url = if std::ptr::eq(span.file, self.layout.video()) {
            source.url.clone()
        } else {
            span.file.url(source.base.as_ref()?)?
        };
        let _origin = source.slots.acquire().await.ok()?;
        let _global = self.requests.acquire().await.ok()?;
        for attempt in 0..2 {
            self.state.lock().unwrap().attempts += 1;
            let response = async {
                let (client, route) = source.routes.for_url(&self.direct, &url).await?;
                http::range(&client, &url, span.start, data, span.file.size).await?;
                Ok::<_, http::Failure>(route)
            }
            .await;
            let error = match response {
                Ok(route) => {
                    self.state.lock().unwrap().route = Some(route);
                    return Some(());
                }
                Err(error) => error,
            };
            self.state.lock().unwrap().last_error = Some(error);
            if !matches!(error, http::Failure::Timeout) || self.sources.len() > 1 || attempt == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(250)).await;
        }
        None
    }
}
