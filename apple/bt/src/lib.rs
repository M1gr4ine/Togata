//! Foreground torrent streaming for Apple's in-process Flutter hosts.
mod manifest;
mod storage;
#[cfg(test)]
mod tests;

use anyhow::{Context, Result, ensure};
use axum::{
    Router,
    body::Body,
    extract::State,
    http::{HeaderMap, Method, StatusCode, header},
    response::Response,
    routing::get,
};
use librqbit::{
    AddTorrent, AddTorrentOptions, ManagedTorrent, Session, SessionOptions,
    storage::StorageFactoryExt,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    ffi::{CStr, CString, c_char},
    io::SeekFrom,
    net::SocketAddr,
    sync::{Arc, LazyLock, Mutex},
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt},
    net::TcpListener,
    runtime::Runtime,
    time::timeout,
};
use tokio_util::sync::CancellationToken;

static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .expect("BT runtime")
});
static OPEN: LazyLock<Mutex<HashMap<String, Arc<Transfer>>>> = LazyLock::new(Default::default);

const TRACKERS: [&str; 3] = [
    "udp://tracker.opentrackr.org:1337/announce",
    "udp://open.stealth.si:80/announce",
    "udp://tracker.torrent.eu.org:451/announce",
];

#[derive(Deserialize)]
struct Open {
    input: String,
    metadata: Option<String>,
    #[serde(default)]
    probe: bool,
    #[cfg(test)]
    peer: Option<SocketAddr>,
}

struct Transfer {
    stop: CancellationToken,
    state: Mutex<Value>,
    read: Mutex<ReadState>,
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

    fn start(request: Open) -> Result<String> {
        let mut random = [0; 24];
        getrandom::fill(&mut random).map_err(|_| anyhow::anyhow!("无法生成播放标识"))?;
        let key: String = random.iter().map(|b| format!("{b:02x}")).collect();
        let transfer = Arc::new(Transfer {
            stop: CancellationToken::new(),
            state: Mutex::new(json!({
                "stream":key, "stage":"metadata", "peers":0, "payload":0,
                "discovered":0, "handshakes":0, "received":0, "rate":0, "uploaded":0,
                "verifiedPieces":0, "pieceBytes":0
            })),
            read: Mutex::default(),
        });
        OPEN.lock().unwrap().insert(key.clone(), transfer.clone());
        RUNTIME.spawn(async move {
            let result = tokio::select! {
                _ = transfer.stop.cancelled() => return,
                result = transfer.run(request) => result,
            };
            if let Err(error) = result {
                let mut state = transfer.state.lock().unwrap();
                state["failure"] = json!(error.to_string());
            }
            transfer.stop.cancel();
        });
        Ok(key)
    }

    async fn run(self: &Arc<Self>, request: Open) -> Result<()> {
        #[cfg(test)]
        let peer = request.peer;
        #[cfg(not(test))]
        let peer: Option<SocketAddr> = None;
        let mut opts = SessionOptions {
            disable_dht: peer.is_some(),
            disable_dht_persistence: true,
            cancellation_token: Some(self.stop.child_token()),
            default_storage_factory: Some(storage::AnonymousStorage.boxed()),
            ..Default::default()
        };
        if peer.is_none() {
            opts.trackers = TRACKERS.into_iter().map(|s| s.parse().unwrap()).collect();
        }
        let session = Session::new_with_opts(std::env::temp_dir(), opts)
            .await
            .context("无法启动 BT 传输")?;
        let mut video = timeout(
            Duration::from_secs(70),
            manifest::resolve(&session, &request.input, request.metadata.as_deref(), peer),
        )
        .await
        .context("等待 BT 清单超时")?
        .context("BT 清单无效或无法取得，请换个版本")?;
        video.peers.extend(peer);
        let opts = AddTorrentOptions {
            only_files: Some(vec![video.index]),
            initial_peers: Some(video.peers),
            ..Default::default()
        };
        let torrent = session
            .add_torrent(AddTorrent::from_bytes(video.torrent), Some(opts))
            .await
            .context("无法添加 BT 视频")?
            .into_handle()
            .context("无法打开 BT 视频")?;
        torrent
            .wait_until_initialized()
            .await
            .context("无法准备 BT 缓存")?;
        {
            let mut state = self.state.lock().unwrap();
            state["stage"] = json!("video");
            state["pieceBytes"] = json!(video.piece);
        }
        let media = async {
            let mut head = vec![0; video.bytes.min(4096) as usize];
            let mut stream = torrent
                .clone()
                .stream(video.index)
                .context("无法读取 BT 视频")?;
            timeout(Duration::from_secs(80), stream.read_exact(&mut head))
                .await
                .context("等待 BT 片头超时")?
                .context("无法读取 BT 片头")?;
            drop(stream);
            ensure!(
                manifest::matches_container(&video.extension, &head),
                "视频片头与封装不一致"
            );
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
                state["bytes"] = json!(video.bytes);
                state["stage"] = json!("decode");
                state["url"] = json!(format!("http://{host}{path}"));
                path
            };
            let endpoint = Endpoint {
                transfer: self.clone(),
                torrent: torrent.clone(),
                file: video.index,
                length: video.bytes,
                host,
            };
            let app = Router::new().route(&path, get(read)).with_state(endpoint);
            axum::serve(listener, app).await.context("BT 播放端口关闭")
        };
        let monitor = async {
            let mut tick = tokio::time::interval(Duration::from_millis(300));
            loop {
                tick.tick().await;
                let stats = torrent.stats();
                ensure!(stats.error.is_none(), "BT 缓存读写失败，请检查设备空间");
                let Some(live) = stats.live else { continue };
                let snapshot = live.snapshot;
                let mut state = self.state.lock().unwrap();
                state["peers"] = json!(snapshot.peer_stats.live);
                state["discovered"] = json!(snapshot.peer_stats.seen);
                state["handshakes"] = json!(snapshot.peer_stats.connecting);
                state["received"] = json!(snapshot.fetched_bytes);
                state["payload"] = json!(snapshot.fetched_bytes);
                state["rate"] = json!((live.download_speed.mbps * 1048576.0) as u64);
                state["uploaded"] = json!(snapshot.uploaded_bytes);
                state["verifiedPieces"] = json!(snapshot.downloaded_and_checked_pieces);
                if request.probe && snapshot.fetched_bytes >= 64 << 20 {
                    state["probeLimit"] = json!(true);
                    anyhow::bail!("本项已达到 64 MiB 核验限额");
                }
            }
        };
        tokio::select! {
            result = media => result,
            result = monitor => result,
        }
    }
}

#[derive(Clone)]
struct Endpoint {
    transfer: Arc<Transfer>,
    torrent: Arc<ManagedTorrent>,
    file: usize,
    length: u64,
    host: String,
}

async fn read(
    State(endpoint): State<Endpoint>,
    method: Method,
    headers: HeaderMap,
) -> Result<Response, StatusCode> {
    let Endpoint {
        transfer,
        torrent,
        file,
        length,
        host,
    } = endpoint;
    if headers.get(header::HOST).and_then(|h| h.to_str().ok()) != Some(&host)
        || transfer.stop.is_cancelled()
    {
        return Err(StatusCode::NOT_FOUND);
    }
    let mut reply = Response::builder()
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CACHE_CONTROL, "no-store");
    let (start, size) = if let Some(raw) = headers.get(header::RANGE) {
        let range = raw
            .to_str()
            .ok()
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
    let mut stream = torrent
        .stream(file)
        .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    stream
        .seek(SeekFrom::Start(start))
        .await
        .map_err(|_| StatusCode::RANGE_NOT_SATISFIABLE)?;
    let cancel = transfer.begin_body();
    let chunks = async_stream::stream! {
        let mut left = size;
        while left > 0 {
            let mut chunk = vec![0; left.min(128*1024) as usize];
            let Some(pending) = transfer.begin_read(&cancel) else { break };
            let count = tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                count = timeout(Duration::from_secs(75),stream.read(&mut chunk)) => count,
            };
            drop(pending);
            let Ok(Ok(n @ 1..)) = count else {
                yield Err(std::io::Error::other("BT 分片读取失败"));
                break;
            };
            chunk.truncate(n);
            left -= n as u64;
            yield Ok(chunk);
        }
    };
    Ok(reply.body(Body::from_stream(chunks)).unwrap())
}

fn command(input: &[u8]) -> Result<Value> {
    let data: Value = serde_json::from_slice(input)?;
    if data["op"] == "btOpen" {
        let key = Transfer::start(serde_json::from_value(data)?)?;
        return Ok(json!({"stream":key}));
    }
    let stream = data["stream"].as_str().context("缺少 BT 播放标识")?;
    let mut active = OPEN.lock().unwrap();
    let transfer = active.get(stream).context("BT 会话已结束")?;
    match data["op"].as_str() {
        Some("btStats") => {
            let mut state = transfer.state.lock().unwrap().clone();
            let waiting = transfer.read.lock().unwrap().waiting;
            state["waitSeconds"] = json!(waiting.map_or(0., |at| at.elapsed().as_secs_f64()));
            Ok(state)
        }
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
        // No persistent torrent metadata cache on Apple. Dart retains the verified edition.
        Some("btKeep") => Ok(json!({})),
        Some("btClose") => {
            transfer.stop.cancel();
            active.remove(stream);
            Ok(json!({}))
        }
        _ => anyhow::bail!("无效的 BT 操作"),
    }
}

/// # Safety
/// Input is a UTF-8 NUL-terminated string borrowed for this call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn apple_bt_command(message: *const c_char) -> *mut c_char {
    let reply = std::panic::catch_unwind(|| command(unsafe { CStr::from_ptr(message) }.to_bytes()));
    let value = match reply {
        Ok(Ok(value)) => value,
        Ok(Err(error)) => json!({"error":error.to_string()}),
        Err(_) => json!({"error":"BT 服务内部错误"}),
    };
    CString::new(value.to_string()).unwrap().into_raw()
}

/// # Safety
/// Free each string returned by apple_bt_command exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn apple_bt_free(reply: *mut c_char) {
    drop(unsafe { CString::from_raw(reply) });
}
