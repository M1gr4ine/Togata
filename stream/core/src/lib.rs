//! Native control API for the shared foreground media transport.
#[cfg(target_os = "android")]
mod android;
mod bridge;
#[cfg(any(test, windows, target_os = "android", target_vendor = "apple"))]
mod discovery;
mod dual_stack;
mod hybrid;
mod manifest;
mod peer_pool;
mod recovery;
mod storage;
mod v2;
mod webseed;
use manifest::Identity;
#[cfg(test)]
mod tests;

use anyhow::{Context, Result, ensure};
use axum::{
    Router,
    body::Body,
    extract::State,
    http::{HeaderMap, Method, StatusCode, Uri, header},
    response::Response,
    routing::get,
};
use hyper_util::{
    rt::{TokioIo, TokioTimer},
    service::TowerToHyperService,
};
use librqbit::{
    AddTorrent, AddTorrentOptions, HandshakeStats, ManagedTorrent, Session, SessionOptions,
    limits::LimitsConfig, storage::StorageFactoryExt,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    ffi::{CStr, CString, c_char},
    io::SeekFrom,
    net::SocketAddr,
    path::PathBuf,
    sync::{
        Arc, LazyLock, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt},
    net::TcpListener,
    runtime::Runtime,
    task::JoinSet,
    time::timeout,
};
use tokio_util::sync::CancellationToken;

static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .expect("media transport runtime")
});
static OPEN: LazyLock<Mutex<HashMap<String, BtSession>>> = LazyLock::new(Default::default);
static RECENT: LazyLock<Mutex<HashMap<Identity, Recent>>> = LazyLock::new(Default::default);
const RECENT_AGE: Duration = Duration::from_secs(600);

const TRACKERS: [&str; 3] = [
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.torrent.eu.org:451/announce",
];

#[derive(Deserialize)]
struct Open {
    input: String,
    #[serde(rename = "episodeFile")]
    episode_file: Option<String>,
    metadata: Option<String>,
    #[serde(default, rename = "pendingMetadata")]
    pending_metadata: bool,
    folder: Option<PathBuf>,
    #[serde(default, rename = "initialPeers")]
    initial_peers: Vec<SocketAddr>,
    #[serde(default)]
    directory: bool,
    #[serde(default)]
    probe: bool,
    #[serde(flatten)]
    network: BtNetwork,
    #[cfg(test)]
    peer: Option<SocketAddr>,
    #[cfg(test)]
    probe_bytes: Option<u64>,
}

// These are session permissions, never properties of a torrent or of a cached
// manifest. A background probe must not publish a port or contact a mirror.
#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct BtNetwork {
    auto_playback: bool,
    allow_network_change: bool,
    listen: bool,
    upnp: bool,
    holepunch: bool,
    web_seed: bool,
    web_seed_urls: Vec<String>,
}

impl BtNetwork {
    fn for_open(mut self, probe: bool) -> Result<Self> {
        if probe {
            return Ok(Self::default());
        }
        self.upnp &= self.listen;
        if !self.web_seed {
            self.web_seed_urls.clear();
        }
        ensure!(
            self.web_seed_urls.len() <= 8 && self.web_seed_urls.iter().all(|s| s.len() <= 8192),
            "BT 镜像数量或地址长度超限"
        );
        Ok(self)
    }
}

// Leave only a terminal snapshot for the player. Holding the Transfer until
// btClose would also keep the mirror connection pools alive in the background.
enum BtSession {
    Active(Arc<Transfer>),
    Interrupted(Value),
}

impl BtSession {
    fn network_changed(&mut self) {
        let Self::Active(transfer) = self else { return };
        if transfer.allow_network_change || transfer.stop.is_cancelled() {
            return;
        }
        transfer.stop.cancel();
        let mut state = transfer.stats();
        state["failureCode"] = json!("bt-network-changed");
        state["failure"] = json!("网络已变化，BT 传输已停止。请确认网络后手动重连。");
        state["url"] = Value::Null;
        state["recovery"] = Value::Null;
        state.as_object_mut().unwrap().remove("priorityPeers");
        for field in ["peers", "connecting", "rate", "webSeedRate", "waitSeconds"] {
            state[field] = json!(0);
        }
        *self = Self::Interrupted(state);
    }
}

struct Transfer {
    allow_network_change: bool,
    directory_reply: Mutex<Option<tokio::sync::oneshot::Sender<manifest::DirectoryReply>>>,
    quota: Option<Arc<librqbit::PeerQuota>>,
    stop: CancellationToken,
    handshakes: Arc<HandshakeStats>,
    state: Mutex<Value>,
    read: Mutex<ReadState>,
    keep: AtomicBool,
    recent: Mutex<Option<(Identity, RecentSource)>>,
    webseed: OnceLock<Arc<webseed::WebSeeds>>,
    served: AtomicU64,
}

#[derive(Clone)]
struct RecentSource {
    network: u64,
    metadata: Vec<u8>,
    peers: Vec<SocketAddr>,
}

struct Recent {
    source: RecentSource,
    expires: Instant,
}

#[derive(Default)]
struct ReadState {
    ticket: u64,
    cancel: CancellationToken,
    waiting: Option<Instant>,
}

// A client can drop the HTTP body while a piece is still pending. In that
// case the old ticket must disappear without clearing a newer GET's wait.
struct PendingRead<'a> {
    state: &'a Mutex<ReadState>,
    ticket: u64,
}

impl Drop for PendingRead<'_> {
    fn drop(&mut self) {
        let mut current = self.state.lock().unwrap();
        if self.ticket == current.ticket {
            current.waiting = None;
        }
    }
}

impl Transfer {
    fn stats(&self) -> Value {
        let mut state = self.state.lock().unwrap().clone();
        self.connection_stats(&mut state);
        state["videoServedBytes"] = json!(self.served.load(Ordering::Relaxed));
        if let Some(seeds) = self.webseed.get()
            && let Value::Object(fields) = seeds.stats()
        {
            state.as_object_mut().unwrap().extend(fields);
        }
        let waiting = self.read.lock().unwrap().waiting;
        state["waitSeconds"] = json!(waiting.map_or(0., |at| at.elapsed().as_secs_f64()));
        state
    }

    // Read the connector's cumulative events directly, even between monitor
    // ticks or after the last live torrent was dropped on failure.
    fn connection_stats(&self, state: &mut Value) {
        if let Some(quota) = &self.quota {
            state["received"] = json!(quota.received());
            state["uploaded"] = json!(quota.sent());
        }
        // The v2 peer driver records connection events at the point of I/O.
        if state["protocol"] == "v2" {
            return;
        }
        let video = self.handshakes.video();
        let Value::Object(fields) = json!(video) else {
            unreachable!()
        };
        state.as_object_mut().unwrap().extend(fields);
        state["observedTcp"] = json!(video.tcp_connections != 0);
        state["observedHandshake"] = json!(video.handshakes != 0);
        state["metadataStats"] = json!(self.handshakes.metadata());
    }

    fn begin_body(&self) -> CancellationToken {
        let mut current = self.read.lock().unwrap();
        current.cancel.cancel();
        current.cancel = self.stop.child_token();
        current.waiting = None;
        current.cancel.clone()
    }

    fn begin_read(&self, body: &CancellationToken) -> Option<PendingRead<'_>> {
        let mut current = self.read.lock().unwrap();
        if body.is_cancelled() {
            return None;
        }
        current.ticket += 1;
        current.waiting = Some(Instant::now());
        Some(PendingRead {
            state: &self.read,
            ticket: current.ticket,
        })
    }

    fn start(mut request: Open) -> Result<String> {
        if let Some(name) = &request.episode_file {
            manifest::segment(name).context("剧集文件名须为有效的单个文件名")?;
        }
        request.network = request.network.for_open(request.probe)?;
        let (directory_reply, pending) = if request.pending_metadata {
            ensure!(
                request.directory
                    && request.network.auto_playback
                    && !request.network.web_seed
                    && request.metadata.is_none(),
                "不能为本次 BT 请求追加目录清单"
            );
            let (sender, receiver) = tokio::sync::oneshot::channel();
            (Some(sender), Some(receiver))
        } else {
            (None, None)
        };
        let mut random = [0; 24];
        getrandom::fill(&mut random).map_err(|_| anyhow::anyhow!("无法生成播放标识"))?;
        let key: String = random.iter().map(|b| format!("{b:02x}")).collect();
        let limit = 64u64 << 20;
        #[cfg(test)]
        let limit = request.probe_bytes.unwrap_or(limit).min(limit);
        let transfer = Arc::new(Transfer {
            allow_network_change: request.network.allow_network_change,
            directory_reply: Mutex::new(directory_reply),
            quota: request
                .probe
                .then(|| Arc::new(librqbit::PeerQuota::new(limit))),
            stop: CancellationToken::new(),
            handshakes: Arc::default(),
            state: Mutex::new(json!({
                "stream":key, "stage":"metadata", "peers":0, "payload":0,
                "headerReady":false,
                "discovered":0, "handshakes":0, "connecting":0, "received":0, "rate":0, "uploaded":0,
                "verifiedPieces":0, "pieceBytes":0, "probeLimit":false, "waitSeconds":0
            })),
            read: Mutex::default(),
            keep: AtomicBool::new(false),
            recent: Mutex::default(),
            webseed: OnceLock::new(),
            served: AtomicU64::new(0),
        });
        {
            let mut active = OPEN.lock().unwrap();
            ensure!(active.len() < 8, "BT 同时播放的会话过多");
            active.insert(key.clone(), BtSession::Active(transfer.clone()));
        }
        RUNTIME.spawn(async move {
            let probe = request.probe;
            let exhausted = async {
                match &transfer.quota {
                    Some(q) => q.wait_exhausted().await,
                    None => std::future::pending().await,
                }
            };
            let result = tokio::select! {
                biased;
                _ = transfer.stop.cancelled() => return,
                _ = exhausted => Err(anyhow::anyhow!("本项已达到 64 MiB 核验限额")),
                _ = tokio::time::sleep(Duration::from_secs(60)), if probe => Err(anyhow::anyhow!("BT 探测已到时间上限")),
                result = transfer.run(request, pending) => result,
            };
            // The session may notice the exhausted budget before this task.
            // Preserve the real reason even when cancellation won that race.
            let limit_hit = transfer.quota.as_ref().is_some_and(|q| q.exhausted());
            let result = if limit_hit {
                Err(anyhow::anyhow!("本项已达到 64 MiB 核验限额"))
            } else {
                result
            };
            if let Err(error) = result {
                transfer.stop.cancel();
                let mut state = transfer.state.lock().unwrap();
                transfer.connection_stats(&mut state);
                state["peers"] = json!(0);
                state["connecting"] = json!(0);
                state["rate"] = json!(0);
                state["url"] = Value::Null;
                if limit_hit {
                    state["probeLimit"] = json!(true);
                    state["failureCode"] = json!("bt-probe-limit");
                }
                state["failure"] = json!(error.to_string());
            }
            transfer.stop.cancel();
        });
        Ok(key)
    }

    async fn run(
        self: &Arc<Self>,
        request: Open,
        pending: Option<manifest::PendingDirectory>,
    ) -> Result<()> {
        #[cfg(test)]
        let peer = request.peer;
        #[cfg(not(test))]
        let peer: Option<SocketAddr> = None;

        #[cfg(target_os = "android")]
        ensure!(request.folder.is_some(), "Android BT 请求缺少应用缓存目录");
        let folder = request.folder.unwrap_or_else(std::env::temp_dir);
        ensure!(folder.is_absolute(), "BT 缓存目录必须是绝对路径");
        tokio::fs::create_dir_all(&folder)
            .await
            .context("无法准备 BT 缓存目录")?;
        storage::check_space(&folder)?;

        let mut magnet = manifest::MagnetInput::parse(
            &request.input,
            request.directory || cfg!(any(target_vendor = "apple", target_os = "android")),
        )?;
        ensure!(
            pending.is_none() || matches!(magnet.as_ref().map(|m| m.id), Some(Identity::V1(_))),
            "追加目录清单只适用于 V1 磁力"
        );
        if peer.is_some()
            && let Some(input) = &mut magnet
        {
            input.trackers.clear();
        }
        let trackers = magnet
            .as_ref()
            .map(|m| m.trackers.clone())
            .unwrap_or_else(|| {
                if peer.is_none() && cfg!(any(target_vendor = "apple", target_os = "android")) {
                    TRACKERS.into_iter().map(str::to_owned).collect()
                } else {
                    vec![]
                }
            });
        let dht = peer_pool::acquire(peer.is_none()).await?;
        let network = &request.network;
        let startup = self.stop.child_token();
        let _end_startup = startup.clone().drop_guard();
        // Only a validated, public V1 video may opt into inbound connections.
        // A magnet may resolve to a hybrid torrent even if it only had a btih.
        let make_options = |v1_video: bool| {
            let listen = v1_video && network.listen && peer.is_none();
            let stop = self.stop.child_token();
            let mut opts = SessionOptions {
                peer_quota: self.quota.clone(),
                handshake_stats: self.handshakes.clone(),
                disable_dht: peer.is_some(),
                listen_loopback_only: peer.is_some(),
                disable_dht_persistence: true,
                shared_dht: dht.handle(),
                cancellation_token: Some(stop.clone()),
                listen_port_range: listen.then_some(0..1),
                enable_upnp_port_forwarding: listen && network.upnp,
                #[cfg(target_os = "android")]
                default_gateway: Some(android::default_gateway),
                enable_holepunch: v1_video && network.holepunch && peer.is_none(),
                // Sessions without inbound options are reused for V1 playback.
                // The connector applies this only to outgoing video handshakes.
                prefer_utp_after_tcp_eof: network.auto_playback && !request.probe && peer.is_none(),
                peer_allowed: peer.is_none().then_some(dual_stack::public_ip),
                ratelimits: LimitsConfig {
                    download_bps: if request.probe {
                        (6u32 << 20).try_into().ok()
                    } else {
                        None
                    },
                    upload_bps: (if request.probe {
                        32u32 << 10
                    } else {
                        128u32 << 10
                    })
                    .try_into()
                    .ok(),
                },
                ..Default::default()
            };
            if peer.is_none() {
                let allowed = trackers.clone();
                let renew = dht
                    .handle()
                    .filter(|_| {
                        network.allow_network_change
                            && network.auto_playback
                            && matches!(magnet.as_ref().map(|m| m.id), Some(Identity::V1(_)))
                    })
                    .map(|worker| worker.cancellation_token().clone());
                let ready = startup.clone();
                opts.extra_peers = Some(Arc::new(move |wire| {
                    use futures_util::{StreamExt, stream};
                    let ordinary = dual_stack::discover(wire, &allowed, stop.clone());
                    let Some(changed) = &renew else {
                        return ordinary;
                    };
                    let fresh = peer_pool::startup_peers(wire, changed.clone(), ready.clone());
                    stream::select(ordinary, fresh).boxed()
                }));
            }
            opts
        };
        let mut session = Session::new_with_opts(folder.clone(), make_options(false))
            .await
            .context("无法启动 BT 传输")?;
        let initial_peers = peer.into_iter().collect::<Vec<_>>();
        let initial_peers = {
            let mut peers = initial_peers;
            if request.directory && request.metadata.is_some() && magnet.is_some() {
                for address in request.initial_peers {
                    if dual_stack::public_peer(address) && !peers.contains(&address) {
                        peers.push(address);
                        if peers.len() == 6 {
                            break;
                        }
                    }
                }
            }
            peers
        };
        let mut pool = None;
        let https_lookup = Mutex::new(recovery::HttpsLookup::default());
        let allow_https = peer.is_none()
            && magnet.is_some()
            && (cfg!(target_os = "android") || request.directory);
        #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
        let mut tracker_tail = None;
        // On desktop and iOS only directory playback opts into the additional
        // trackers. Never announce offline fixtures.
        #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
        let mut lookup = magnet
            .as_ref()
            .filter(|_| {
                peer.is_none()
                    && (cfg!(target_os = "android") || request.directory && !request.probe)
            })
            .map(|input| {
                // Retain the rest of this same lookup only for V1 playback.
                // No additional endpoint is polled before manifest validation.
                let tail = (network.auto_playback
                    && !request.probe
                    && matches!(input.id, Identity::V1(_)))
                .then(|| {
                    let (send, receive) = tokio::sync::oneshot::channel();
                    tracker_tail = Some(receive);
                    send
                });
                Box::pin(self.discover(
                    input.id.wire(),
                    network.auto_playback,
                    network.auto_playback
                        && request.directory
                        && matches!(input.id, Identity::V1(_)),
                    &https_lookup,
                    tail,
                ))
            });
        let (data, peers) = if let Some(input) = &magnet {
            let warmed = peer_pool::recent(input.id, dht.generation());
            if let Some(data) = request.metadata {
                let peers = warmed.map(|entry| entry.peers).unwrap_or_default();
                (manifest::decode_prefetched(&data)?, peers)
            } else if let Some(warmed) = warmed {
                drop(pending);
                (warmed.metadata, warmed.peers)
            } else if let Identity::V2 { .. } = input.id {
                let mut peers =
                    v2::Pool::new(self, &session, input.id.wire(), &trackers, &initial_peers)
                        .await?;
                let (bytes, source) = timeout(Duration::from_secs(70), peers.metadata(input.id))
                    .await
                    .context("等待 BT 清单超时")??;
                pool = Some(peers);
                (bytes, vec![source])
            } else {
                let fetch = manifest::fetch(&session, input, initial_peers.clone());
                #[cfg(not(any(windows, target_os = "android", target_vendor = "apple")))]
                let fetch = manifest::with_directory(pending, fetch);
                #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
                let fetch = self.metadata_with_discovery(
                    &session,
                    input,
                    fetch,
                    &mut lookup,
                    network.auto_playback
                        && request.directory
                        && matches!(input.id, Identity::V1(_)),
                    pending,
                );
                timeout(Duration::from_secs(70), fetch)
                    .await
                    .context("等待 BT 清单超时")?
                    .context("无法取得 BT 清单")?
            }
        } else {
            ensure!(request.metadata.is_none(), "预取种子清单需要匹配的磁力标识");
            (manifest::read_local(&request.input).await?, vec![])
        };
        let peers = prioritized_peers(initial_peers, peers);
        self.state.lock().unwrap()["stage"] = json!("manifest");
        let mut video = manifest::validate_request(
            &data,
            magnet.as_ref().map(|m| m.id),
            peers,
            request.episode_file.as_deref(),
        )?;
        if let Some(magnet) = &magnet
            && video.torrent.len() <= manifest::MAX_PREFETCHED_METADATA
        {
            *self.recent.lock().unwrap() = Some((
                magnet.id,
                RecentSource {
                    network: dht.generation(),
                    metadata: video.torrent.clone(),
                    peers: vec![],
                },
            ));
        }

        if network.web_seed
            && let Some(seeds) = webseed::from_sources(
                &data,
                &request.input,
                &video,
                &network.web_seed_urls,
                self.stop.clone(),
            )
        {
            let _ = self.webseed.set(seeds);
        }

        let storage = storage::SelectedStorage {
            folder: folder.clone(),
            video: video.index,
        };
        if let Some(layout) = video.v2.take() {
            startup.cancel();
            let pool = match pool {
                Some(pool) => pool,
                None => v2::Pool::new(self, &session, layout.wire, &trackers, &video.peers).await?,
            };
            return v2::play(self, &video, layout, pool, storage).await;
        }
        if peer.is_none() && (network.listen || network.holepunch) {
            session.cancellation_token().cancel();
            session = Session::new_with_opts(folder.clone(), make_options(true))
                .await
                .context("无法启动 BT 正片传输")?;
        }
        let options = AddTorrentOptions {
            only_files: Some(vec![video.index]),
            initial_peers: Some(video.peers.clone()),
            trackers: Some(trackers),
            storage_factory: Some(storage.boxed()),
            ..Default::default()
        };
        let torrent = add_video(&session, &video, options).await?;
        {
            let mut state = self.state.lock().unwrap();
            state["inbound"] = json!(session.inbound_status());
            state["portMapping"] = json!(session.port_mapping_status());
            state["stage"] = json!("video");
            state["pieceBytes"] = json!(video.piece);
            state["bytes"] = json!(video.bytes);
        }
        #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
        let lookup = {
            let retry_hash = magnet
                .as_ref()
                .filter(|_| network.auto_playback && allow_https)
                .map(|input| input.id.wire());
            let timing = &https_lookup;
            let failed = timing.lock().unwrap().failed;
            (lookup.is_some() || retry_hash.is_some() && failed).then_some(async move {
                if let Some(first) = lookup
                    && let Some(peers) = first.await
                {
                    return Some(peers);
                }
                if let Some(hash) = retry_hash {
                    return self.retry_discovery(hash, timing).await;
                }
                None
            })
        };
        #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
        let read = self.head_with_discovery(
            &torrent,
            &video,
            lookup,
            tracker_tail,
            &folder,
            network.auto_playback,
        );
        #[cfg(not(any(windows, target_os = "android", target_vendor = "apple")))]
        let read = async {
            self.prepare(&torrent, &video, &folder).await?;
            Ok::<_, anyhow::Error>(torrent.clone())
        };
        let torrent = timeout(Duration::from_secs(80), read)
            .await
            .with_context(|| {
                self.state.lock().unwrap()["failureCode"] = json!("bt-head-timeout");
                "等待 BT 片头超时"
            })??;
        startup.cancel();

        let media = self.expose(&video, Source::V1(torrent.clone(), video.index));
        let _final_stats = FinalStats(self, &torrent);
        let monitor = async {
            let mut tick = tokio::time::interval(Duration::from_millis(300));
            loop {
                tick.tick().await;
                storage::check_space(&folder)?;
                if network.upnp {
                    self.state.lock().unwrap()["portMapping"] =
                        json!(session.port_mapping_status());
                }
                self.update_stats(&torrent, self.keep.load(Ordering::Relaxed))?;
            }
        };
        tokio::select! {
            result = media => result,
            result = monitor => result,
            _ = recovery::watch(
                self,
                &session,
                &torrent,
                dht.generation(),
                allow_https,
                network.auto_playback,
                https_lookup.into_inner().unwrap(),
            ), if !request.probe => Ok(()),
        }
    }

    async fn expose(self: &Arc<Self>, video: &manifest::Video, source: Source) -> Result<()> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .context("无法创建本机播放端口")?;
        let host = listener.local_addr()?.to_string();
        let path = {
            let mut state = self.state.lock().unwrap();
            let path = format!(
                "/{}/video.{}",
                state["stream"].as_str().unwrap(),
                video.extension
            );
            state["name"] = json!(video.name);
            state.as_object_mut().unwrap().remove("discovery");
            state["stage"] = json!("decode");
            state["url"] = json!(format!("http://{host}{path}"));
            path
        };
        let endpoint = Endpoint {
            transfer: self.clone(),
            source,
            length: video.bytes,
            host,
            path: path.clone(),
        };
        let app = Router::new()
            .route(&path, get(read_range))
            .with_state(endpoint);
        serve_ranges(listener, app).await
    }

    async fn prepare(
        &self,
        torrent: &Arc<ManagedTorrent>,
        video: &manifest::Video,
        folder: &std::path::Path,
    ) -> Result<()> {
        let _final_stats = FinalStats(self, torrent);
        let read = async {
            let _head = hybrid::start(
                self,
                torrent,
                video.index,
                0,
                video.bytes.min(8192),
                &self.stop,
            );
            let mut head = vec![0; video.bytes.min(8192) as usize];
            let mut stream = torrent
                .clone()
                .stream(video.index)
                .context("无法读取 BT 视频")?;
            stream
                .read_exact(&mut head)
                .await
                .context("无法读取 BT 片头")?;
            ensure!(
                manifest::matches_container(&video.extension, &head),
                "视频片头与封装不一致"
            );
            self.update_stats(torrent, true)?;
            self.state.lock().unwrap()["headerReady"] = json!(true);
            Ok(())
        };
        let monitor = async {
            let mut tick = tokio::time::interval(Duration::from_millis(300));
            loop {
                tick.tick().await;
                storage::check_space(folder)?;
                self.update_stats(torrent, false)?;
            }
        };
        tokio::select! { result = read => result, result = monitor => result }
    }

    fn update_stats(&self, torrent: &Arc<ManagedTorrent>, capture: bool) -> Result<()> {
        let stats = torrent.stats();
        ensure!(stats.error.is_none(), "BT 缓存读写失败，请检查设备空间");
        let Some(live) = stats.live else {
            return Ok(());
        };
        let snapshot = live.snapshot;
        let mut state = self.state.lock().unwrap();
        state["peers"] = json!(snapshot.peer_stats.live);
        state["discovered"] = json!(snapshot.peer_stats.seen);
        state["connecting"] = json!(snapshot.peer_stats.connecting);
        state["received"] = json!(snapshot.fetched_bytes);
        state["payload"] = json!(snapshot.fetched_bytes);
        state["rate"] = json!((live.download_speed.mbps * 1048576.0) as u64);
        state["uploaded"] = json!(snapshot.uploaded_bytes);
        state["verifiedPieces"] = json!(snapshot.downloaded_and_checked_pieces);
        drop(state);
        if capture {
            peer_pool::capture(self, torrent);
        }
        Ok(())
    }
}

// A timeout or probe limit can drop prepare() before its next 300 ms tick.
// Capture the active torrent before the session releases it, including any
// peers added after startup. Preserve the original error.
struct FinalStats<'a>(&'a Transfer, &'a Arc<ManagedTorrent>);

impl Drop for FinalStats<'_> {
    fn drop(&mut self) {
        let _ = self
            .0
            .update_stats(self.1, self.0.keep.load(Ordering::Relaxed));
    }
}

fn prioritized_peers(first: Vec<SocketAddr>, others: Vec<SocketAddr>) -> Vec<SocketAddr> {
    let mut seen = HashSet::new();
    first
        .into_iter()
        .chain(others)
        .filter(|addr| seen.insert(*addr))
        .collect()
}

async fn add_video(
    session: &Arc<Session>,
    video: &manifest::Video,
    options: AddTorrentOptions,
) -> Result<Arc<ManagedTorrent>> {
    let torrent = session
        .add_torrent(AddTorrent::from_bytes(video.torrent.clone()), Some(options))
        .await
        .context("无法添加 BT 视频")?
        .into_handle()
        .context("无法打开 BT 视频")?;
    torrent
        .wait_until_initialized()
        .await
        .context("无法准备 BT 缓存")?;
    Ok(torrent)
}

async fn serve_ranges(listener: TcpListener, app: Router) -> Result<()> {
    let mut clients = JoinSet::new();
    loop {
        tokio::select! {
            biased;
            joined = clients.join_next(), if !clients.is_empty() => {
                joined.unwrap().context("BT 区间处理任务已中断")?;
            }
            incoming = listener.accept() => {
                let (socket, _) = incoming.context("BT 播放端口关闭")?;
                if clients.len() == 16 { continue; }
                let service = TowerToHyperService::new(app.clone());
                clients.spawn(async move {
                    let mut http = hyper::server::conn::http1::Builder::new();
                    http.timer(TokioTimer::new())
                        .header_read_timeout(Duration::from_secs(5))
                        .max_buf_size(8192)
                        .keep_alive(false);
                    // A seek abandons the decoder's outstanding HTTP response.
                    let _ = http.serve_connection(TokioIo::new(socket), service).await;
                });
            }
        }
    }
}

#[derive(Clone)]
enum Source {
    V1(Arc<ManagedTorrent>, usize),
    V2(v2::Reader),
}

#[derive(Clone)]
struct Endpoint {
    transfer: Arc<Transfer>,
    source: Source,
    length: u64,
    host: String,
    path: String,
}

async fn read_range(
    State(endpoint): State<Endpoint>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
) -> Result<Response, StatusCode> {
    let Endpoint {
        transfer,
        source,
        length,
        host,
        path,
    } = endpoint;
    if uri.scheme().is_some()
        || uri.authority().is_some()
        || uri.path_and_query().map(|part| part.as_str()) != Some(path.as_str())
        || headers.get_all(header::HOST).iter().count() != 1
        || headers.get(header::HOST).and_then(|h| h.to_str().ok()) != Some(&host)
        || transfer.stop.is_cancelled()
    {
        return Err(StatusCode::NOT_FOUND);
    }
    let mut reply = Response::builder()
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CACHE_CONTROL, "no-store");
    let (start, size) = if let Some(raw) = headers.get(header::RANGE) {
        let range = (headers.get_all(header::RANGE).iter().count() == 1)
            .then(|| raw.to_str().ok())
            .flatten()
            .and_then(|s| http_range_header::parse_range_header(s).ok())
            .and_then(|range| range.validate(length).ok());
        let Some([span]) = range.as_deref() else {
            return Ok(reply
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{length}"))
                .body(Body::empty())
                .unwrap());
        };
        let (first, last) = (*span.start(), *span.end());
        reply = reply.status(StatusCode::PARTIAL_CONTENT).header(
            header::CONTENT_RANGE,
            format!("bytes {first}-{last}/{length}"),
        );
        (first, last - first + 1)
    } else {
        (0, length)
    };
    reply = reply.header(header::CONTENT_LENGTH, size);
    if method == Method::HEAD {
        return Ok(reply.body(Body::empty()).unwrap());
    }
    let mut stream = match &source {
        Source::V1(torrent, file) => {
            let mut stream = torrent
                .clone()
                .stream(*file)
                .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
            stream
                .seek(SeekFrom::Start(start))
                .await
                .map_err(|_| StatusCode::RANGE_NOT_SATISFIABLE)?;
            Some(stream)
        }
        Source::V2(_) => None,
    };
    let cancel = transfer.begin_body();
    let chunks = async_stream::stream! {
        let window = match &source {
            Source::V1(torrent, file) => Some(hybrid::start(&transfer, torrent, *file, start, size, &cancel)),
            Source::V2(_) => None,
        };
        let mut left = size;
        while left > 0 {
            let mut chunk = vec![0; left.min(128*1024) as usize];
            let Some(pending) = transfer.begin_read(&cancel) else { break };
            let count = tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                count = timeout(Duration::from_secs(75), async {
                    match (&mut stream, &source) {
                        (Some(s), _) => s.read(&mut chunk).await,
                        (None, Source::V2(reader)) => reader.read(start + (size - left), &mut chunk).await,
                        _ => unreachable!(),
                    }
                }) => count,
            };
            drop(pending);
            let Ok(Ok(n @ 1..)) = count else {
                yield Err(std::io::Error::other("BT 分片读取失败"));
                break;
            };
            chunk.truncate(n);
            left -= n as u64;
            // HTTP body bytes, including re-reads.
            transfer.served.fetch_add(n as u64, Ordering::Relaxed);
            if let Some(window) = &window {
                window.advance(start + (size - left));
            }
            yield Ok(chunk);
        }
    };
    Ok(reply.body(Body::from_stream(chunks)).unwrap())
}

pub fn command(input: &[u8]) -> Result<Value> {
    let mut data: Value = serde_json::from_slice(input)?;
    if let Some(result) = bridge::command(&data) {
        return result;
    }
    if data["op"] == "btOpen" {
        let key = Transfer::start(serde_json::from_value(data)?)?;
        return Ok(json!({"stream":key}));
    }
    let stream = data["stream"].as_str().context("缺少 BT 播放标识")?;
    let mut active = OPEN.lock().unwrap();
    if data["op"] == "btClose" {
        if let Some(BtSession::Active(transfer)) = active.remove(stream) {
            transfer.stop.cancel();
            if transfer.keep.load(Ordering::Relaxed)
                && transfer.state.lock().unwrap()["failure"].is_null()
                && let Some((id, source)) = transfer.recent.lock().unwrap().take()
            {
                peer_pool::remember(id, source);
            }
        }
        return Ok(json!({}));
    }
    let transfer = match active.get(stream).context("BT 会话已结束")? {
        BtSession::Active(transfer) => transfer,
        BtSession::Interrupted(state) => {
            return match data["op"].as_str() {
                Some("btStats") => Ok(state.clone()),
                // A directory fetch may finish after the network notification
                // but before the next opening poll. Discard it without masking the failure.
                Some("btMetadata") => Ok(json!({})),
                Some("btSeekArm") => Ok(json!({"ticket": null})),
                Some("btSeek") => Ok(json!({"interrupted": false})),
                _ => anyhow::bail!("网络已变化，BT 传输已停止。"),
            };
        }
    };
    match data["op"].as_str() {
        Some("btMetadata") => {
            use manifest::DirectoryReply;
            // A late reply belongs only to the original open, never to a
            // replacement stream. Decoding and validation run on the worker.
            if let Some(sender) = transfer.directory_reply.lock().unwrap().take() {
                let result = match (data["metadata"].take(), data["invalid"] == true) {
                    (Value::String(text), false) => DirectoryReply::Data(text),
                    (Value::Null, false) => DirectoryReply::Unavailable,
                    _ => DirectoryReply::Invalid,
                };
                let _ = sender.send(result);
            }
            Ok(json!({}))
        }
        Some("btStats") => Ok(transfer.stats()),
        Some("btSeekArm") => {
            let current = transfer.read.lock().unwrap();
            Ok(json!({"ticket":current.waiting.map(|_| current.ticket)}))
        }
        Some("btSeek") => {
            let mut current = transfer.read.lock().unwrap();
            let interrupt = data["ticket"] == current.ticket && current.waiting.take().is_some();
            if interrupt {
                current.cancel.cancel();
            }
            Ok(json!({"interrupted":interrupt}))
        }
        Some("btKeep") => {
            let state = transfer.state.lock().unwrap();
            ensure!(state["url"].is_string(), "BT 正片还未就绪");
            transfer.keep.store(true, Ordering::Relaxed);
            Ok(json!({}))
        }
        _ => anyhow::bail!("无效的 BT 操作"),
    }
}

/// # Safety
/// Input is a UTF-8 NUL-terminated string borrowed for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn togata_core_command(message: *const c_char) -> *mut c_char {
    let reply = std::panic::catch_unwind(|| command(unsafe { CStr::from_ptr(message) }.to_bytes()));
    let value = match reply {
        Ok(Ok(value)) => value,
        Ok(Err(error)) => json!({"error":error.to_string()}),
        Err(_) => json!({"error":"媒体传输内部错误"}),
    };
    CString::new(value.to_string()).unwrap().into_raw()
}

/// # Safety
/// Free each string returned by togata_core_command exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn togata_core_free(reply: *mut c_char) {
    drop(unsafe { CString::from_raw(reply) });
}
