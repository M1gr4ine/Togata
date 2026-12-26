//! BEP 52 transport. The truncated hash is used only on the peer wire.
//! Cache entries, metadata identity and piece proofs use the full hashes.
mod layout;
mod merkle;
mod scheduler;
mod wire;

pub(crate) use layout::{Layout, layout};

use crate::{
    Source, Transfer,
    manifest::{self, Identity, Video},
    storage,
};
use anyhow::{Context, Result, ensure};
use futures_util::{
    StreamExt,
    stream::{BoxStream, FuturesUnordered, SelectAll},
};
use librqbit::{Session, dht::Id20, storage::TorrentStorage};
use librqbit_tracker_comms::{
    TorrentStatsProvider, TrackerComms, TrackerCommsStats, UdpTrackerClient,
};
use ring::digest;
use serde_json::json;
use std::{
    collections::{BTreeSet, HashSet, VecDeque},
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    sync::{mpsc, oneshot},
    time::timeout,
};
use wire::Peer;

pub(crate) type Hash = [u8; 32];
const BLOCK: usize = 16 << 10;

pub(crate) fn sha256(data: &[u8]) -> Hash {
    digest::digest(&digest::SHA256, data)
        .as_ref()
        .try_into()
        .unwrap()
}

pub(crate) fn sha1(data: &[u8]) -> [u8; 20] {
    digest::digest(&digest::SHA1_FOR_LEGACY_USE_ONLY, data)
        .as_ref()
        .try_into()
        .unwrap()
}

struct TrackerStats(Arc<Transfer>);

impl TorrentStatsProvider for TrackerStats {
    fn get(&self) -> TrackerCommsStats {
        let state = self.0.state.lock().unwrap();
        TrackerCommsStats {
            total_bytes: state["bytes"].as_u64().unwrap_or(1),
            downloaded_bytes: state["payload"].as_u64().unwrap_or(0),
            ..Default::default()
        }
    }
}

pub(crate) struct Pool {
    transfer: Arc<Transfer>,
    session: Arc<Session>,
    wire: Id20,
    peer_id: Id20,
    candidates: VecDeque<SocketAddr>,
    known: HashSet<SocketAddr>,
    discovered: mpsc::Receiver<SocketAddr>,
}

impl Pool {
    pub async fn new(
        transfer: &Arc<Transfer>,
        session: &Arc<Session>,
        wire: Id20,
        trackers: &[String],
        initial: &[SocketAddr],
    ) -> Result<Self> {
        // A hybrid may have been discovered through a v1-only magnet. Apply
        // the same public-address filter to that peer list as to DHT results.
        #[cfg(test)]
        let test_peers = initial;
        let initial = crate::dual_stack::balanced(initial.iter().copied(), 256);
        #[cfg(test)]
        let initial = {
            let mut peers = initial;
            for &address in test_peers {
                if address.ip().is_loopback()
                    && address.port() != 0
                    && !peers.contains(&address)
                    && peers.len() < 256
                {
                    peers.push(address);
                }
            }
            peers
        };
        let mut id = *b"-TG3100-000000000000";
        getrandom::fill(&mut id[8..]).map_err(|_| anyhow::anyhow!("无法生成 BT 节点标识"))?;
        let peer_id = Id20::new(id);
        {
            let mut state = transfer.state.lock().unwrap();
            transfer.connection_stats(&mut state);
            state["protocol"] = json!("v2");
            state["discovered"] = json!(initial.len());
        }

        let (tx, discovered) = mpsc::channel(256);
        let mut sources: SelectAll<BoxStream<'static, SocketAddr>> = SelectAll::new();
        if let Some(dht) = session.get_dht() {
            sources.push(dht.get_peers(wire, None).boxed());
            sources.push(crate::dual_stack::discover(
                wire,
                trackers,
                transfer.stop.clone(),
            ));
        }
        if session.get_dht().is_some() && !trackers.is_empty() {
            // Only the existing allowlist is eligible. Ignore announce URLs,
            // web seeds, PEX and peer addresses from untrusted metainfo.
            let urls = trackers
                .iter()
                .filter(|s| crate::TRACKERS.contains(&s.as_str()))
                .map(|s| url::Url::parse(s))
                .collect::<Result<_, _>>()?;
            let udp = UdpTrackerClient::new(transfer.stop.child_token()).await?;
            if let Some(stream) = TrackerComms::start(
                wire,
                peer_id,
                urls,
                Box::new(TrackerStats(transfer.clone())),
                None,
                None,
                reqwest::Client::builder().no_proxy().build()?,
                udp,
            ) {
                sources.push(stream);
            }
        }
        let stop = transfer.stop.clone();
        // Drain the DHT's unbounded receiver even during long pauses. Store
        // only a bounded set of public candidates, never the raw responses.
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = stop.cancelled() => break,
                    _ = tx.closed() => break,
                    next = sources.next() => {
                        let Some(addr) = next else {break};
                        if crate::dual_stack::public_peer(addr) {
                            let _ = tx.try_send(addr);
                        }
                    }
                }
            }
        });
        Ok(Self {
            transfer: transfer.clone(),
            session: session.clone(),
            wire,
            peer_id,
            candidates: initial.iter().copied().collect(),
            known: initial.iter().copied().collect(),
            discovered,
        })
    }

    fn discover(&mut self, addr: SocketAddr) {
        if self.known.len() < 4096 && self.known.insert(addr) {
            self.candidates.push_back(addr);
            self.transfer.state.lock().unwrap()["discovered"] = json!(self.known.len());
        }
    }

    async fn metadata_peer(&mut self) -> Result<Peer> {
        let mut attempts = FuturesUnordered::new();
        let mut addresses = HashSet::new();
        let mut open = true;
        loop {
            while attempts.len() < 8 {
                // Unfinished dials remain eligible for video after metadata succeeds.
                let Some(address) = self
                    .candidates
                    .iter()
                    .copied()
                    .find(|a| !addresses.contains(a))
                else {
                    break;
                };
                addresses.insert(address);
                let attempt = Peer::connect(
                    self.transfer.clone(),
                    self.session.clone(),
                    address,
                    self.wire,
                    self.peer_id,
                    true,
                );
                attempts.push(async move { (address, attempt.await) });
            }
            self.transfer.state.lock().unwrap()["connecting"] = json!(attempts.len());
            ensure!(open || !attempts.is_empty(), "没有可用的 V2 节点");
            tokio::select! {
                next = attempts.next(), if !attempts.is_empty() => {
                    let (address,result) = next.unwrap();
                    addresses.remove(&address);
                    self.candidates.retain(|a| *a != address);
                    if let Ok(peer) = result {
                        self.transfer.state.lock().unwrap()["connecting"] = json!(0);
                        return Ok(peer);
                    }
                }
                found = self.discovered.recv(), if open && attempts.len()<8 => {
                    let Some(addr) = found else { open=false; continue; };
                    self.discover(addr);
                }
            }
        }
    }

    pub async fn metadata(&mut self, id: Identity) -> Result<(Vec<u8>, SocketAddr)> {
        loop {
            let mut peer = self.metadata_peer().await?;
            let response = timeout(Duration::from_secs(20), peer.metadata(id)).await;
            if let Ok(Ok(bytes)) = response {
                self.candidates.push_front(peer.address);
                return Ok((bytes, peer.address));
            }
            if self.discovered.is_closed() && self.candidates.is_empty() {
                anyhow::bail!("V2 清单获取或身份校验失败");
            }
        }
    }
}

struct Cache {
    file: storage::PieceFile,
    ready: Mutex<BTreeSet<u32>>,
    limit: usize,
    piece: u32,
    bytes: u64,
}

impl Cache {
    fn index(&self, offset: u64) -> Result<u32> {
        ensure!(offset < self.bytes, "BT 读取超出范围");
        Ok((offset / u64::from(self.piece)).try_into()?)
    }

    // Publish only after the complete piece has passed hash and media checks.
    // Hold the same lock through pread, discard and slot reuse. A speech read
    // that arrived before eviction must never see a different piece.
    fn publish(&self, index: u32, data: &[u8], focus: u32) -> Result<usize> {
        let mut ready = self.ready.lock().unwrap();
        let piece = u64::from(self.piece);
        if ready.len() >= self.limit {
            // Pin the container header and the player's current piece.
            let mut removable = ready.iter().copied().filter(|&i| i != 0 && i != focus);
            let first = removable.next().context("BT 缓存无法腾出空间")?;
            let last = removable.next_back().unwrap_or(first);
            let victim = if first.abs_diff(focus) >= last.abs_diff(focus) {
                first
            } else {
                last
            };
            let offset = u64::from(victim) * piece;
            ready.remove(&victim);
            self.file
                .discard_video(offset, piece.min(self.bytes - offset))?;
        }
        self.file.pwrite_all(0, u64::from(index) * piece, data)?;
        ready.insert(index);
        Ok(ready.len())
    }

    fn read(&self, offset: u64, size: usize) -> Result<Vec<u8>> {
        let index = self.index(offset)?;
        let ready = self.ready.lock().unwrap();
        ensure!(ready.contains(&index), "V2 分片尚未通过校验");
        let end = self
            .bytes
            .min((u64::from(index) + 1) * u64::from(self.piece));
        let mut bytes = vec![0; size.min((end - offset) as usize)];
        self.file.pread_exact(0, offset, &mut bytes)?;
        Ok(bytes)
    }
}

struct Request {
    index: u32,
    offset: u64,
    playback: bool,
    done: oneshot::Sender<()>,
}

#[derive(Clone)]
pub(crate) struct Reader {
    requests: mpsc::Sender<Request>,
    cache: Arc<Cache>,
}

impl Reader {
    // An independent audio reader must never enqueue a request or cancel a
    // playback read. The ready bit is published only after all writes succeed.
    pub(crate) async fn read_verified_at(&self, offset: u64, size: usize) -> Result<Vec<u8>> {
        let cache = self.cache.clone();
        tokio::task::spawn_blocking(move || cache.read(offset, size)).await?
    }

    async fn read_at(&self, offset: u64, size: usize, playback: bool) -> Result<Vec<u8>> {
        // Cache hits advance the playback window too. The scheduler pins the
        // current piece until the next GET or the next chunk takes its place.
        let index = self.cache.index(offset)?;
        let (done, wait) = oneshot::channel();
        self.requests
            .send(Request {
                index,
                offset,
                playback,
                done,
            })
            .await
            .context("BT 读取中止")?;
        wait.await?;
        self.read_verified_at(offset, size).await
    }

    pub async fn read(&self, offset: u64, dst: &mut [u8]) -> std::io::Result<usize> {
        let bytes = self
            .read_at(offset, dst.len(), true)
            .await
            .map_err(std::io::Error::other)?;
        dst[..bytes.len()].copy_from_slice(&bytes);
        Ok(bytes.len())
    }
}

pub(crate) async fn play(
    transfer: &Arc<Transfer>,
    video: &Video,
    layout: Layout,
    pool: Pool,
    storage: storage::SelectedStorage,
) -> Result<()> {
    let cache = Arc::new(Cache {
        file: storage.create_cache(vec![video.bytes])?,
        ready: Mutex::default(),
        limit: (1 << 30) / video.piece as usize,
        piece: video.piece,
        bytes: video.bytes,
    });
    {
        let mut state = transfer.state.lock().unwrap();
        state["stage"] = json!("video");
        state["pieceBytes"] = json!(video.piece);
        state["bytes"] = json!(video.bytes);
    }
    let (requests, rx) = mpsc::channel(4);
    let download = scheduler::Download::new(pool, layout, cache.clone());
    let run = async {
        let reader = Reader { requests, cache };
        let head = timeout(Duration::from_secs(80), reader.read_at(0, 8192, false))
            .await
            .with_context(|| {
                transfer.state.lock().unwrap()["failureCode"] = json!("bt-head-timeout");
                "等待 BT 片头超时"
            })??;
        ensure!(
            manifest::matches_container(&video.extension, &head),
            "视频片头与封装不一致"
        );
        transfer.state.lock().unwrap()["headerReady"] = json!(true);
        transfer.expose(video, Source::V2(reader)).await
    };
    let monitor = async {
        let mut tick = tokio::time::interval(Duration::from_millis(300));
        let mut sample = (Instant::now(), 0u64);
        loop {
            tick.tick().await;
            storage::check_space(&storage.folder)?;
            ensure!(
                !transfer
                    .scan_declined
                    .load(std::sync::atomic::Ordering::Acquire),
                "系统防护拒绝了 BT 分片"
            );
            if sample.0.elapsed() >= Duration::from_secs(1) {
                let mut state = transfer.state.lock().unwrap();
                let current = state["payload"].as_u64().unwrap_or(0);
                state["rate"] =
                    json!(((current - sample.1) as f64 / sample.0.elapsed().as_secs_f64()) as u64);
                sample = (Instant::now(), current);
            }
        }
    };
    tokio::select! {
        result = run => result,
        result = download.serve(rx) => result,
        result = monitor => result,
    }
}

#[cfg(test)]
#[tokio::test]
async fn verified_reader_does_not_queue_or_cross_a_piece() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let file = storage::SelectedStorage {
        folder: folder.path().to_owned(),
        video: 0,
        name: "fixture.mp4".into(),
        safety: Arc::new(crate::safety::MediaSafety::new()?),
        declined: Arc::default(),
    }
    .create_cache(vec![BLOCK as u64 * 2])?;
    let cache = Arc::new(Cache {
        file,
        ready: Mutex::default(),
        limit: 3,
        piece: BLOCK as u32,
        bytes: BLOCK as u64 * 2,
    });
    let (requests, mut rx) = mpsc::channel(1);
    let reader = Reader {
        requests,
        cache: cache.clone(),
    };
    cache.file.pwrite_all(0, 0, &vec![7; BLOCK])?;
    assert!(reader.read_verified_at(0, 1).await.is_err());
    cache.ready.lock().unwrap().insert(0);
    assert_eq!(reader.read_verified_at(BLOCK as u64 - 2, 7).await?, [7, 7]);
    assert!(reader.read_verified_at(BLOCK as u64, 4).await.is_err());
    assert!(reader.read_verified_at(u64::MAX, 1).await.is_err());
    assert!(matches!(
        rx.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    ));
    Ok(())
}

#[cfg(test)]
#[tokio::test]
async fn rolling_cache_pins_header_and_focus_then_requires_refetch() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let bytes = (BLOCK * 6 + 17) as u64;
    let file = storage::SelectedStorage {
        folder: folder.path().to_owned(),
        video: 0,
        name: "fixture.mp4".into(),
        safety: Arc::new(crate::safety::MediaSafety::new()?),
        declined: Arc::default(),
    }
    .create_cache(vec![bytes])?;
    let cache = Arc::new(Cache {
        file,
        ready: Mutex::default(),
        limit: 3,
        piece: BLOCK as u32,
        bytes,
    });
    let (requests, mut rx) = mpsc::channel(1);
    let reader = Reader {
        requests,
        cache: cache.clone(),
    };
    for i in 0..3 {
        cache.publish(i, &vec![i as u8; BLOCK], 1)?;
    }
    // Reuse the farthest slot for a short tail without retaining its suffix.
    assert_eq!(cache.publish(6, &[6; 17], 1)?, 3);
    assert_eq!(cache.read(0, 1)?, [0]);
    assert_eq!(cache.read(BLOCK as u64, 1)?, [1]);
    assert_eq!(cache.read(bytes - 17, BLOCK)?, [6; 17]);
    let offset = 2 * BLOCK as u64;
    assert!(reader.read_verified_at(offset, 1).await.is_err());
    assert!(cache.file.pread_exact(0, offset, &mut [0]).is_err());
    assert!(rx.try_recv().is_err());
    let refill = async {
        let request = rx.recv().await.unwrap();
        assert_eq!(request.index, 2);
        assert!(!cache.ready.lock().unwrap().contains(&request.index));
        assert_eq!(cache.publish(2, &vec![2; BLOCK], request.index)?, 3);
        request.done.send(()).unwrap();
        Ok::<_, anyhow::Error>(())
    };
    let (read, result) = tokio::join!(reader.read_at(offset, 1, true), refill);
    result?;
    assert_eq!(read?, [2]);
    assert!(reader.read_verified_at(bytes - 1, 1).await.is_err());
    Ok(())
}
