use std::collections::HashMap;
use std::fmt::Write as _;
use std::future::Future;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};
use bytes::{Bytes, BytesMut};
use http::{Method, StatusCode, Uri, header};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::OwnedWriteHalf;
use tokio::sync::{OnceCell, Semaphore, oneshot, watch};
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::cache::Cache;
use crate::net::{self, Incoming, Mode, Origin, Use};
use crate::relay::{self, Request, reply};
use crate::transport;

pub use crate::net::{WebSeedRoute, public_webseed_answers, trusted_webseed, webseed_route};

#[path = "mobile_hls.rs"]
mod hls;

const UPSTREAM_TIMEOUT: Duration = Duration::from_secs(25);

type VpnCheck = fn(IpAddr) -> bool;
type ProxyCheck = fn(&str) -> Option<String>;
static VPN_CHECK: Mutex<Option<VpnCheck>> = Mutex::new(None);
static NETWORK_GENERATION: LazyLock<watch::Sender<u64>> = LazyLock::new(|| watch::Sender::new(0));
static TRACKER_CLIENTS: Mutex<Option<Arc<net::TrackerClients>>> = Mutex::new(None);
static MEDIA_ORIGIN: Mutex<Option<Arc<Origin>>> = Mutex::new(None);
static PROXY_CHECK: Mutex<Option<ProxyCheck>> = Mutex::new(None);

pub fn set_system_proxy_check(check: ProxyCheck) {
    *PROXY_CHECK.lock().unwrap() = Some(check);
}

// A second dual-stack lookup filtered to IPv4 cannot independently verify
// the synthetic A records. Ask the system for AF_INET only and keep every
// answer for comparison. The preceding lookup_host initializes Winsock.
#[cfg(any(windows, target_vendor = "apple", target_os = "android"))]
fn resolve_tracker_ipv4(host: &str) -> Option<Vec<Ipv4Addr>> {
    #[cfg(not(windows))]
    use libc::{
        AF_INET, SOCK_STREAM, addrinfo as AddrInfo, freeaddrinfo, getaddrinfo,
        sockaddr_in as SockAddrIn,
    };
    #[cfg(windows)]
    use windows_sys::Win32::Networking::WinSock::{
        ADDRINFOA as AddrInfo, AF_INET, SOCK_STREAM, SOCKADDR_IN as SockAddrIn,
        freeaddrinfo, getaddrinfo,
    };

    let name = std::ffi::CString::new(host).ok()?;
    // SAFETY: getaddrinfo receives a live C string and zeroed input hints.
    // Its list is owned until freeaddrinfo and only AF_INET records of
    // sufficient size are read, copying the network-order bytes out.
    unsafe {
        let mut hints: AddrInfo = std::mem::zeroed();
        hints.ai_family = AF_INET as _;
        hints.ai_socktype = SOCK_STREAM;
        let mut first = std::ptr::null_mut();
        if getaddrinfo(name.as_ptr().cast(), std::ptr::null(), &hints, &mut first) != 0
            || first.is_null()
        {
            return None;
        }
        let mut result = Vec::new();
        let mut cursor = first;
        while let Some(entry) = cursor.as_ref() {
            if entry.ai_family != hints.ai_family
                || entry.ai_addr.is_null()
                || (entry.ai_addrlen as usize) < size_of::<SockAddrIn>()
            {
                result.clear();
                break;
            }
            let address = &*entry.ai_addr.cast::<SockAddrIn>();
            #[cfg(windows)]
            let raw = address.sin_addr.S_un.S_addr;
            #[cfg(not(windows))]
            let raw = address.sin_addr.s_addr;
            result.push(raw.to_ne_bytes().into());
            cursor = entry.ai_next;
        }
        freeaddrinfo(first);
        (!result.is_empty()).then_some(result)
    }
}

pub(crate) async fn tracker_ipv4(host: &str) -> Option<Vec<Ipv4Addr>> {
    #[cfg(any(windows, target_vendor = "apple", target_os = "android"))]
    {
        let host = host.to_owned();
        tokio::task::spawn_blocking(move || resolve_tracker_ipv4(&host)).await.ok()?
    }
    #[cfg(not(any(windows, target_vendor = "apple", target_os = "android")))]
    {
        let _ = host;
        None
    }
}

// System APIs receive only the origin. They cannot see a signed path, a
// catalogue query, an HLS key name or a tracker announce payload.
fn checked_origin(origin: &str) -> Result<()> {
    let url = Url::parse(origin).map_err(|_| anyhow!("代理目标无效。"))?;
    ensure!(
        matches!(url.scheme(), "http" | "https")
            && url.port().is_none()
            && url.origin().ascii_serialization() == origin,
        "代理目标必须是标准端口的网站来源。"
    );
    net::resolve_mobile(&format!("https://{}", url.authority()), None)?;
    Ok(())
}

fn checked_proxy(choice: &str) -> Result<Option<Uri>> {
    if choice == "DIRECT" {
        return Ok(None);
    }
    let invalid = || anyhow!("系统没有提供可用的 HTTP 代理。");
    let proxy: Uri = choice.parse().map_err(|_| invalid())?;
    let authority = proxy.authority().context("代理缺少主机。")?;
    let host = authority.host();
    let port = proxy
        .port_u16()
        .filter(|port| *port != 0)
        .ok_or_else(invalid)?;
    ensure!(
        proxy.scheme_str() == Some("http")
            && choice == format!("http://{authority}")
            && !authority.as_str().contains('@')
            && !host.is_empty()
            && host.len() <= 253
            && !host.starts_with('.') && !host.contains(".."),
        invalid()
    );
    // Android InetSocketAddress can return an expanded IPv6 literal.
    // Canonicalize it for both Dart and reqwest before comparing loopback.
    if let Some(literal) = host.strip_prefix('[').and_then(|host| host.strip_suffix(']')) {
        let ip: std::net::Ipv6Addr = literal.parse().map_err(|_| invalid())?;
        return Ok(Some(format!("http://[{ip}]:{port}").parse()?));
    }
    ensure!(
        host.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-'),
        invalid()
    );
    Ok(Some(proxy))
}

pub(crate) fn proxy_choice(origin: &str) -> Result<Option<Uri>> {
    checked_origin(origin)?;
    #[cfg(target_vendor = "apple")]
    let choice = crate::vpn_apple::system_proxy(origin);
    #[cfg(not(target_vendor = "apple"))]
    let choice = {
        let check = *PROXY_CHECK.lock().unwrap();
        check.and_then(|check| check(origin))
    };
    checked_proxy(&choice.context("无法读取系统代理。")?)
}

/// Dart HttpClient uses a single validated HTTP proxy or a system DIRECT
/// decision. A missing, malformed or unsupported policy is never DIRECT.
pub fn system_proxy(origin: &str) -> Result<String> {
    match proxy_choice(origin)? {
        Some(proxy) => Ok(format!("PROXY {}", proxy.authority().unwrap())),
        None => Ok("DIRECT".to_owned()),
    }
}

pub fn set_vpn_route_check(check: VpnCheck) {
    *VPN_CHECK.lock().unwrap() = Some(check);
}

pub fn vpn_routes(address: IpAddr) -> bool {
    #[cfg(windows)]
    return crate::vpn_windows::vpn_routes(address);
    #[cfg(target_vendor = "apple")]
    return crate::vpn_apple::vpn_routes(address);
    #[cfg(not(any(windows, target_vendor = "apple")))]
    {
        let check = *VPN_CHECK.lock().unwrap();
        check.is_some_and(|check| check(address))
    }
}

pub fn is_public_peer(address: IpAddr) -> bool {
    net::public_address(address)
}

pub fn network_changed() {
    // New requests use a fresh pool and resolve again on the new active network.
    TRACKER_CLIENTS.lock().unwrap().take();
    MEDIA_ORIGIN.lock().unwrap().take();
    NETWORK_GENERATION.send_modify(|generation| *generation = generation.wrapping_add(1));
}

fn media_origin() -> Result<Arc<Origin>> {
    let mut current = MEDIA_ORIGIN.lock().unwrap();
    if let Some(origin) = current.as_ref() {
        return Ok(origin.clone());
    }
    let origin = Arc::new(Origin::with_platform(true)?);
    *current = Some(origin.clone());
    Ok(origin)
}

fn tracker_clients() -> Result<Arc<net::TrackerClients>> {
    let mut slot = TRACKER_CLIENTS.lock().unwrap();
    if let Some(clients) = slot.as_ref() {
        return Ok(clients.clone());
    }
    let next = Arc::new(net::TrackerClients::new()?);
    *slot = Some(next.clone());
    Ok(next)
}

/// A handle owns the loopback listener and its in-flight requests.
pub struct Relay {
    pub url: String,
    blocked: Arc<AtomicBool>,
    cancel: CancellationToken,
    issue: Arc<OnceLock<String>>,
    prefetch: Arc<Mutex<Prefetch>>,
}

impl Relay {
    pub fn probe_issue(&self) -> Option<&str> {
        self.issue.get().map(String::as_str)
    }

    pub fn set_prefetch(&self, enabled: bool) {
        let mut prefetch = self.prefetch.lock().unwrap();
        prefetch.enabled = enabled;
        prefetch.serial = prefetch.serial.wrapping_add(1);
        prefetch.pending = None;
        prefetch.buffer = None;
    }

    pub fn buffer(&self, seconds: f64, speed: f64) -> Result<()> {
        let mut state = self.prefetch.lock().unwrap();
        let generation = *NETWORK_GENERATION.borrow();
        let sample = net::PlaybackBuffer::update(state.sample(generation), seconds, speed)?;
        state.buffer = Some((generation, sample));
        Ok(())
    }

    pub fn playback_failed(&self) -> bool {
        self.prefetch
            .lock()
            .unwrap()
            .issue
            .failed
            .load(Ordering::Acquire)
    }

    pub fn had_policy_block(&self) -> bool {
        self.blocked.load(Ordering::Relaxed)
    }

    pub fn policy_blocked(&self) -> bool {
        self.prefetch
            .lock()
            .unwrap()
            .issue
            .blocked
            .load(Ordering::Relaxed)
    }

    pub fn seek(&self) {
        let mut state = self.prefetch.lock().unwrap();
        state.serial = state.serial.wrapping_add(1);
        state.pending = None;
        state.buffer = None;
        // In-flight reads retain their own flag and cannot poison a later seek.
        state.issue = Arc::default();
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        self.set_prefetch(false);
        self.cancel.cancel();
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
enum Kind {
    File,
    Playlist,
    Auxiliary,
    Segment,
    Key,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct Resource {
    kind: Kind,
    url: Url,
    duration: Option<Duration>,
    separate_tracks: bool,
    auxiliary: bool,
    timing: Option<SegmentTime>,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct SegmentTime {
    first: Arc<Url>,
    start: Duration,
    marked: bool,
}

impl Resource {
    fn name(&self, index: usize) -> String {
        let extension = match self.kind {
            Kind::Playlist | Kind::Auxiliary => ".m3u8".to_owned(),
            Kind::Key => ".key".to_owned(),
            _ => self
                .url
                .path()
                .rsplit_once('.')
                .map_or_else(String::new, |(_, ext)| {
                    let ext = ext.to_ascii_lowercase();
                    if matches!(
                        ext.as_str(),
                        "mkv"
                            | "mp4"
                            | "m4v"
                            | "webm"
                            | "mov"
                            | "avi"
                            | "ogv"
                            | "ts"
                            | "m4s"
                            | "aac"
                            | "mp3"
                            | "vtt"
                            | "cmfv"
                            | "cmfa"
                    ) {
                        format!(".{ext}")
                    } else {
                        String::new()
                    }
                }),
        };
        format!("{index}{extension}")
    }
}

struct Resources {
    names: HashMap<Resource, String>,
    entries: HashMap<String, Resource>,
    next: HashMap<String, Option<String>>,
    clocks: HashMap<Arc<Url>, Arc<OnceCell<Option<i64>>>>,
    snapshots: HashMap<Url, (u64, Arc<Playlist>)>,
    url_chars: usize,
}

struct Playlist {
    url: Url,
    body: Bytes,
    compared: bool,
}

impl Playlist {
    async fn read<F, T>(
        mut received: Incoming,
        source: Url,
        separate_tracks: bool,
        deadline: Instant,
        plan: &crate::protection::Plan,
        upstream: F,
    ) -> Result<Self>
    where
        F: Fn(Url, Mode) -> T,
        T: Future<Output = Result<Incoming>>,
    {
        ensure!(
            received.status == StatusCode::OK,
            "播放源返回 HTTP {}。",
            received.status
        );
        let body = received.read(hls::LIMIT, false).await?;
        let mut playlist = Self {
            url: received.url,
            body,
            compared: false,
        };
        if !separate_tracks && let Some(first) = hls::splices(&playlist.body, &playlist.url)? {
            playlist.compared = true;
            // A fixed edit must keep its original sequence numbers. An unavailable
            // second snapshot isn't evidence of moving inserts.
            let base = &playlist.url;
            let compare = async move {
                let mut other = follow_redirects(source, None, deadline, plan, upstream).await?;
                ensure!(
                    other.url == *base && other.status == StatusCode::OK,
                    hls::INVALID
                );
                let second = other.read(hls::LIMIT, false).await?;
                hls::splices(&second, &other.url)
            };
            if let Ok(Ok(Some(second))) = tokio::time::timeout_at(deadline, compare).await
                && first.moved(&second)
            {
                playlist.body = Bytes::from(first.movie);
            }
        }
        Ok(playlist)
    }
}

#[derive(Default)]
struct Prefetch {
    enabled: bool,
    serial: u64,
    pending: Option<Pending>,
    issue: Arc<PlaybackIssue>,
    buffer: Option<(u64, net::PlaybackBuffer)>,
}

impl Prefetch {
    fn sample(&self, generation: u64) -> Option<net::PlaybackBuffer> {
        self.buffer
            .filter(|(epoch, _)| *epoch == generation)
            .map(|(_, sample)| sample)
    }
}

#[derive(Default)]
struct PlaybackIssue {
    failed: AtomicBool,
    blocked: AtomicBool,
}

// Only a decoder GET can fail playback. Socket writes belong to the decoder
// (it closes them on seek), so report upstream/validation failures explicitly.
struct MediaFault {
    playback: Option<Arc<PlaybackIssue>>,
    blocked: Arc<AtomicBool>,
}

impl MediaFault {
    fn report(&self) {
        if let Some(issue) = &self.playback {
            issue.failed.store(true, Ordering::Release);
        }
    }

    fn check_policy(&self, error: &anyhow::Error) {
        if crate::Failure::blocked(error) {
            self.blocked.store(true, Ordering::Relaxed);
            if let Some(issue) = &self.playback {
                issue.blocked.store(true, Ordering::Relaxed);
                self.report();
            }
        }
    }

    async fn reject(&self, write: &mut OwnedWriteHalf, status: &str) -> Result<()> {
        self.report();
        reply::empty(write, status).await
    }

    async fn next(&self, received: &mut Incoming) -> Result<Option<Bytes>> {
        received.next().await.inspect_err(|_| self.report())
    }

    fn check_length(&self, valid: bool) -> Result<()> {
        if valid {
            return Ok(());
        }
        self.report();
        Err(anyhow!("媒体响应长度不符。"))
    }
}

struct Pending {
    url: Url,
    range: Option<String>,
    generation: u64,
    claim: oneshot::Sender<()>,
    response: oneshot::Receiver<Incoming>,
}

struct SegmentRequest<'a> {
    prefetch: &'a Mutex<Prefetch>,
    serial: u64,
    complete: bool,
}

impl Drop for SegmentRequest<'_> {
    fn drop(&mut self) {
        if !self.complete {
            let mut prefetch = self.prefetch.lock().unwrap();
            if prefetch.serial == self.serial {
                prefetch.pending = None;
            }
        }
    }
}

impl SegmentRequest<'_> {
    fn start_next<F, T>(&self, url: Url, range: Option<String>, generation: u64, upstream: F)
    where
        F: Fn(Url, Method, Option<String>, net::Fetch) -> T + Send + 'static,
        T: Future<Output = Result<Incoming>> + Send + 'static,
    {
        let mut network = NETWORK_GENERATION.subscribe();
        let mut prefetch = self.prefetch.lock().unwrap();
        let buffer = prefetch.sample(generation);
        if prefetch.serial != self.serial
            || *network.borrow_and_update() != generation
            || buffer.is_some_and(|sample| !sample.prefetch())
        {
            return;
        }
        let (claim, claimed) = oneshot::channel();
        let (mut deliver, response) = oneshot::channel();
        prefetch.pending = Some(Pending {
            url: url.clone(),
            range: range.clone(),
            generation,
            claim,
            response,
        });
        tokio::spawn(async move {
            let claimed = async {
                tokio::select! {
                    biased;
                    _ = tokio::time::sleep(Duration::from_secs(8)) => Err(()),
                    result = claimed => result.map_err(|_| ()),
                }
            };
            // Keep the unread response in the worker. The decoder validates it
            // and follows any redirects only after claiming this exact request.
            let fetched = async move {
                tokio::time::timeout(
                    UPSTREAM_TIMEOUT,
                    upstream(url, Method::GET, range, net::Fetch::segment(buffer)),
                )
                .await
                .ok()
                .and_then(Result::ok)
                // A failed speculative request leaves the player's request to the normal path.
                .filter(|response| {
                    matches!(response.status, StatusCode::OK | StatusCode::PARTIAL_CONTENT)
                        || is_redirect(response.status)
                })
                .ok_or(())
            };
            let result = tokio::select! {
                biased;
                _ = deliver.closed() => return,
                _ = network.changed() => return,
                result = async { tokio::try_join!(biased; claimed, fetched) } => result,
            };
            if let Ok(((), response)) = result {
                let _ = deliver.send(response);
            }
        });
    }
}

struct Session {
    plan: crate::protection::Plan,
    blocked: Arc<AtomicBool>,
    vod_only: bool,
    auto: bool,
    issue: Arc<OnceLock<String>>,
    address: SocketAddr,
    prefix: String,
    cancel: CancellationToken,
    slots: Semaphore,
    resources: Mutex<Resources>,
    prefetch: Arc<Mutex<Prefetch>>,
    playlists: Arc<Cache<(Url, u64, bool), Playlist>>,
}

/// Bind a playback address from an entered Tokio runtime without fetching the source.
pub fn open(url: &str, hls: bool, vod_only: bool) -> Result<Relay> {
    open_with_mode(url, hls, vod_only, "system")
}

/// The root route governs every rewritten child, including redirects and
/// encryption keys. Eligibility for a proxy or VPN is checked on every host.
pub fn open_with_mode(url: &str, hls: bool, vod_only: bool, mode: &str) -> Result<Relay> {
    open_with_policy(url, hls, vod_only, mode, None)
}

pub fn open_with_policy(
    url: &str,
    hls: bool,
    vod_only: bool,
    mode: &str,
    protection: Option<&serde_json::Value>,
) -> Result<Relay> {
    let mode = match mode {
        "system" => Mode::System,
        "auto" => Mode::Auto,
        "direct" => Mode::Direct,
        _ => return Err(anyhow!("未知媒体线路。")),
    };
    let plan = crate::protection::Plan::mobile(mode, protection)?;
    open_relay(
        url,
        hls,
        vod_only,
        plan,
        |url, method, range, request, mode| async move {
            media_origin()?
                .send_request(&url, mode, method, range.as_deref(), None, request)
                .await
        },
    )
}

#[cfg(test)]
fn open_with<F, T>(url: &str, hls: bool, vod_only: bool, upstream: F) -> Result<Relay>
where
    F: Fn(Url, Method, Option<String>) -> T + Copy + Send + 'static,
    T: Future<Output = Result<Incoming>> + Send + 'static,
{
    open_relay(
        url,
        hls,
        vod_only,
        Mode::System,
        move |url, method, range, _, _| upstream(url, method, range),
    )
}

fn open_relay<F, T>(
    url: &str,
    hls: bool,
    vod_only: bool,
    plan: impl Into<crate::protection::Plan>,
    upstream: F,
) -> Result<Relay>
where
    F: Fn(Url, Method, Option<String>, net::Fetch, Mode) -> T + Copy + Send + 'static,
    T: Future<Output = Result<Incoming>> + Send + 'static,
{
    let root = Resource {
        kind: if hls { Kind::Playlist } else { Kind::File },
        url: net::resolve_mobile(url, None)?,
        duration: None,
        separate_tracks: false,
        auxiliary: false,
        timing: None,
    };
    let plan = plan.into().at(&root.url)?;
    let blocked = Arc::new(AtomicBool::new(false));
    let (listener, address, token) = relay::bind()?;
    let prefix = format!("/{token}/");
    let name = root.name(0);
    let url = format!("http://{address}{prefix}{name}");
    let cancel = CancellationToken::new();
    let issue = Arc::new(OnceLock::new());
    let prefetch = Arc::new(Mutex::default());
    let session = Arc::new(Session {
        vod_only,
        auto: plan.mode == Mode::Auto && !vod_only && hls,
        plan,
        blocked: blocked.clone(),
        issue: issue.clone(),
        address,
        prefix,
        cancel: cancel.clone(),
        slots: Semaphore::new(16),
        prefetch: prefetch.clone(),
        resources: Mutex::new(Resources {
            url_chars: root.url.as_str().len(),
            names: HashMap::from([(root.clone(), name.clone())]),
            entries: HashMap::from([(name, root)]),
            next: HashMap::new(),
            clocks: HashMap::new(),
            snapshots: HashMap::new(),
        }),
        // Simultaneous probes share the fetch, but a live manifest reload must reach its origin.
        playlists: Cache::new(4, 0, 0, Duration::ZERO, |entry: &Playlist| entry.body.len()),
    });
    tokio::spawn(async move {
        while let Some((stream, _)) = tokio::select! {
            _ = session.cancel.cancelled() => None,
            accepted = listener.accept() => accepted.ok(),
        } {
            let session = session.clone();
            tokio::spawn(async move {
                let (mut read, mut write) = stream.into_split();
                let Ok(_slot) = session.slots.try_acquire() else {
                    return reply::empty(&mut write, "503 Service Unavailable").await;
                };
                let request = tokio::select! {
                    _ = session.cancel.cancelled() => return Ok(()),
                    request = tokio::time::timeout(
                        Duration::from_secs(3),
                        relay::request(&mut read, session.address)
                    ) => request,
                };
                let request = match request {
                    Ok(Ok(request)) => request,
                    Ok(Err(status)) => return reply::empty(&mut write, status).await,
                    Err(_) => return Ok(()),
                };
                // Dropping a decoder request during seek cancels that fetch, not the whole relay.
                let mut unexpected = [0];
                tokio::select! {
                    biased;
                    _ = session.cancel.cancelled() => Ok(()),
                    _ = read.read(&mut unexpected) => Ok(()),
                    result = session.serve(request, &mut write, upstream) => result,
                }
            });
        }
    });
    Ok(Relay {
        url,
        blocked,
        cancel,
        issue,
        prefetch,
    })
}

impl Session {
    async fn serve<F, T>(
        &self,
        request: Request,
        write: &mut OwnedWriteHalf,
        upstream: F,
    ) -> Result<()>
    where
        F: Fn(Url, Method, Option<String>, net::Fetch, Mode) -> T + Copy + Send + 'static,
        T: Future<Output = Result<Incoming>> + Send + 'static,
    {
        let name = request.path.strip_prefix(&self.prefix).unwrap_or_default();
        let (entry, next, clock) = {
            let resources = self.resources.lock().unwrap();
            let entry = resources.entries.get(name).cloned();
            let clock = entry
                .as_ref()
                .and_then(|entry| entry.timing.as_ref())
                .map(|time| resources.clocks[&time.first].clone());
            let next = resources
                .next
                .get(name)
                .and_then(Option::as_ref)
                .map(|name| resources.entries[name].url.clone());
            (entry, next, clock)
        };
        let Some(entry) = entry else {
            return reply::empty(write, "404 Not Found").await;
        };
        let range = match &request.range {
            Some(value) => match Range::parse(value) {
                Some(range) => Some(range),
                None => return reply::empty(write, "416 Range Not Satisfiable").await,
            },
            None => None,
        };
        // The decoder sees an empty 502. Keep a safe first cause for this probe
        // only, without forwarding upstream errors that can contain signed URLs.
        let issue = self.issue.clone();
        let vod_only = self.vod_only;
        let stage = match entry.kind {
            Kind::Playlist | Kind::Auxiliary => "播放清单",
            Kind::Key => "分片密钥",
            Kind::Segment => "视频分片",
            Kind::File => "视频文件",
        };
        let kind = entry.kind;
        let generation = *NETWORK_GENERATION.borrow();
        let (fault, usage) = {
            let state = self.prefetch.lock().unwrap();
            let fault = MediaFault {
                playback: (!request.head
                    && !self.vod_only
                    && !entry.auxiliary
                    && kind != Kind::File)
                    .then(|| state.issue.clone()),
                blocked: self.blocked.clone(),
            };
            let usage = match kind {
                Kind::Playlist | Kind::Auxiliary => Use::Text.into(),
                Kind::Segment
                    if self.auto
                        && state.enabled
                        && entry.duration.is_some()
                        && !entry.auxiliary =>
                {
                    net::Fetch::segment(state.sample(generation))
                }
                Kind::Segment | Kind::Key => Use::Segment.into(),
                Kind::File => Use::File.into(),
            };
            (fault, usage)
        };
        let plan = self.plan.clone();
        let request_upstream = move |url,
                                     method: Method,
                                     range: Option<String>,
                                     pending: Option<Pending>| async move {
            let deadline = Instant::now() + UPSTREAM_TIMEOUT;
            let first = match pending {
                Some(pending) => {
                    if pending.claim.send(()).is_ok() {
                        tokio::time::timeout_at(deadline, pending.response)
                            .await
                            .context("媒体来源未响应。")?
                            .ok()
                            .filter(|_| *NETWORK_GENERATION.borrow() == pending.generation)
                    } else {
                        None
                    }
                }
                _ => None,
            };
            let result = follow_redirects(url, first, deadline, &plan, move |url, mode| {
                upstream(url, method.clone(), range.clone(), usage, mode)
            })
            .await;
            if vod_only {
                match &result {
                    Err(error) if error.is::<net::FakeIpError>() => {
                        issue.get_or_init(|| format!("{stage}返回 Fake-IP，当前线路无法安全连接。"));
                    }
                    Err(_) => {
                        issue.get_or_init(|| format!("{stage}连接失败。"));
                    }
                    // A decoder can probe past EOF and learn the size from a 416.
                    Ok(reply) if !reply.status.is_success()
                        && reply.status != StatusCode::RANGE_NOT_SATISFIABLE => {
                        issue.get_or_init(|| format!("{stage}返回 HTTP {}。", reply.status.as_u16()));
                    }
                    Ok(_) => {}
                }
            }
            result
        };
        if matches!(kind, Kind::Playlist | Kind::Auxiliary) {
            let key = (entry.url.clone(), generation, entry.separate_tracks);
            let pinned = self
                .resources
                .lock()
                .unwrap()
                .snapshots
                .get(&entry.url)
                .filter(|(network, _)| *network == generation && !entry.separate_tracks)
                .map(|(_, data)| data.clone());
            let fetched = async move {
                if let Some(data) = pinned {
                    return Ok(data);
                }
                let source = entry.url.clone();
                let snapshot_plan = self.plan.clone();
                let ticket = self.playlists.load(key, async move || {
                    // Leave the mobile decoder time to open the first segment within
                    // its 12 second network timeout, even on a slow manifest fetch.
                    let deadline = Instant::now() + Duration::from_secs(9);
                    let received =
                        request_upstream(source.clone(), Method::GET, None, None).await?;
                    Playlist::read(
                        received,
                        source,
                        entry.separate_tracks,
                        deadline,
                        &snapshot_plan,
                        move |url, mode| upstream(url, Method::GET, None, Use::Text.into(), mode),
                    )
                    .await
                })?;
                let data = ticket.get().await?;
                if data.compared {
                    let mut resources = self.resources.lock().unwrap();
                    resources
                        .snapshots
                        .retain(|_, (network, _)| *network == generation);
                    let bytes = resources
                        .snapshots
                        .values()
                        .map(|(_, item)| item.body.len())
                        .sum::<usize>();
                    if bytes + data.body.len() <= 4 * hls::LIMIT {
                        resources
                            .snapshots
                            .insert(entry.url, (generation, data.clone()));
                    }
                }
                Ok::<_, anyhow::Error>(data)
            }
            .await;
            let bytes = fetched.and_then(|data| {
                self.rewrite_playlist(
                    &data.body,
                    &data.url,
                    entry.separate_tracks,
                    entry.auxiliary,
                )
            });
            return match bytes {
                Ok(bytes) => {
                    reply::full(
                        write,
                        "application/vnd.apple.mpegurl",
                        bytes.as_bytes(),
                        &request,
                    )
                    .await
                }
                Err(error) => {
                    fault.check_policy(&error);
                    if self.vod_only {
                        self.issue.get_or_init(|| "播放清单读取或格式校验失败。".to_owned());
                    }
                    reply::empty(write, "502 Bad Gateway").await
                }
            };
        }
        let method = if request.head {
            Method::HEAD
        } else {
            Method::GET
        };
        let (mut segment, pending) = {
            let mut prefetch = self.prefetch.lock().unwrap();
            if self.auto
                && prefetch.enabled
                && kind == Kind::Segment
                && !entry.auxiliary
                && !request.head
            {
                prefetch.serial = prefetch.serial.wrapping_add(1);
                let pending = prefetch.pending.take().filter(|pending| {
                    pending.generation == generation
                        && pending.url == entry.url
                        && pending.range == request.range
                });
                (
                    Some(SegmentRequest {
                        prefetch: &self.prefetch,
                        serial: prefetch.serial,
                        complete: false,
                    }),
                    pending,
                )
            } else {
                (None, None)
            }
        };
        let range_header = request.range.clone();
        let origin = entry.url.origin();
        let timing = entry.timing.zip(clock).filter(|_| !request.head);
        if let Some((time, first)) = &timing
            && !time.start.is_zero()
            && !first.initialized()
        {
            // A resume can request the middle of the film before segment zero.
            let fetch_first = request_upstream.clone();
            let anchor = first
                .get_or_try_init(|| async move {
                    let mut source =
                        fetch_first((*time.first).clone(), Method::GET, None, None).await?;
                    ensure!(source.status == StatusCode::OK, "TS 首片读取失败。");
                    let prefix = source.read(crate::hls::PROBE, true).await?;
                    Ok::<_, anyhow::Error>(video_pts(&prefix))
                })
                .await;
            if let Err(error) = anchor {
                fault.check_policy(&error);
                return fault.reject(write, "502 Bad Gateway").await;
            }
        }
        // Ranges into an adjusted segment refer to the retimed bytes, including
        // requests starting in the middle of a PES timestamp.
        let upstream_range = request
            .range
            .clone()
            .filter(|value| timing.is_none() || value == "bytes=0-");
        let received = match request_upstream(entry.url, method, upstream_range, pending).await {
            Ok(response) => response,
            Err(error) => {
                fault.check_policy(&error);
                return fault.reject(write, "502 Bad Gateway").await;
            }
        };
        let duration = entry.duration.filter(|_| {
            self.auto && !request.head && range_header.as_deref().is_none_or(|r| r == "bytes=0-")
        });
        let segment_request = &segment;
        let result = send_media(
            write,
            received,
            entry.kind,
            &request,
            range,
            duration,
            timing,
            &fault,
            move |received| {
                if let (Some(segment), Some(next)) = (segment_request, next)
                    && received.url.origin() == origin
                    && let Ok(mode) = self.plan.restrict(&next, self.plan.mode)
                {
                    segment.start_next(
                        next,
                        range_header,
                        generation,
                        move |url, method, range, request| {
                            upstream(url, method, range, request, mode)
                        },
                    );
                }
            },
        )
        .await;
        if let Some(segment) = &mut segment {
            segment.complete = result.is_ok();
        }
        result
    }

    fn rewrite_playlist(
        &self,
        body: &[u8],
        base: &Url,
        separate_tracks: bool,
        auxiliary: bool,
    ) -> Result<String> {
        let text = std::str::from_utf8(body)?.trim_start_matches('\u{feff}');
        let separate_tracks = separate_tracks || text.contains("#EXT-X-MEDIA:");
        // Use the desktop parser only for independent, clear TS VOD. The mobile
        // validator below still handles all supported formats and every URL.
        let timeline = if !separate_tracks && text.contains("#EXT-X-DISCONTINUITY") {
            crate::hls::lines(text)
                .and_then(|lines| crate::hls::playlist(base, &lines, false))
                .ok()
                .filter(|list| {
                    list.resets > 0 && list.parts.iter().all(|p| p.url.path().ends_with(".ts"))
                })
        } else {
            None
        };
        let first = timeline
            .as_ref()
            .map(|list| Arc::new(list.parts[0].url.clone()));
        let mut parts = timeline.iter().flat_map(|list| &list.parts);
        let mut resources = self.resources.lock().unwrap();
        let mut staged = HashMap::new();
        let mut sequence = Vec::new();
        let mut total = resources.url_chars;
        let mut local = |reference: &str, kind, duration| {
            let key = Resource {
                kind,
                url: net::resolve_mobile(reference, Some(base))?,
                duration,
                separate_tracks: matches!(kind, Kind::Playlist | Kind::Auxiliary)
                    && separate_tracks,
                auxiliary: auxiliary || kind == Kind::Auxiliary,
                timing: parts.next().map(|part| SegmentTime {
                    first: first.as_ref().unwrap().clone(),
                    start: Duration::from_secs_f64(part.start),
                    marked: part.after_break,
                }),
            };
            let name =
                if let Some(existing) = resources.names.get(&key).or_else(|| staged.get(&key)) {
                    existing.clone()
                } else {
                    let index = resources.names.len() + staged.len();
                    total += key.url.as_str().len();
                    ensure!(index < 24000 && total <= 8 * 1024 * 1024, hls::INVALID);
                    let name = key.name(index);
                    staged.insert(key, name.clone());
                    name
                };
            if self.auto && !auxiliary && kind == Kind::Segment {
                sequence.push(name.clone());
            }
            Ok(format!("http://{}{}{name}", self.address, self.prefix))
        };
        let (rewritten, regular) = hls::rewrite(body, self.vod_only, &mut local)?;
        if let Some(first) = first {
            resources.clocks.entry(first).or_default();
        }
        for (resource, name) in staged {
            resources.entries.insert(name.clone(), resource.clone());
            resources.names.insert(resource, name);
        }
        resources.url_chars = total;
        for (index, name) in sequence.iter().enumerate() {
            let next = sequence.get(index + 1).filter(|next| {
                let current = &resources.entries[name];
                let following = &resources.entries[*next];
                regular
                    && current.duration.is_some()
                    && following.duration.is_some()
                    && current.url != following.url
                    && current.url.origin() == following.url.origin()
                    && name.ends_with(".ts")
                    && next.ends_with(".ts")
            });
            let existing = resources
                .next
                .entry(name.clone())
                .or_insert_with(|| next.cloned());
            if existing.as_ref() != next {
                // A URI reused with another successor has no unambiguous lookahead.
                *existing = None;
            }
        }
        Ok(rewritten)
    }
}

fn is_redirect(status: StatusCode) -> bool {
    matches!(status.as_u16(), 301 | 302 | 303 | 307 | 308)
}

async fn follow_redirects<F, T>(
    mut url: Url,
    mut first: Option<Incoming>,
    deadline: Instant,
    plan: &crate::protection::Plan,
    send: F,
) -> Result<Incoming>
where
    F: Fn(Url, Mode) -> T,
    T: Future<Output = Result<Incoming>>,
{
    let mut mode = plan.mode;
    for hop in 0..=5 {
        // Include a prefetched first response in the route of the redirect chain.
        mode = plan.restrict(&url, mode)?;
        let response = match first.take() {
            Some(response) => response,
            None => tokio::time::timeout_at(deadline, send(url.clone(), mode))
                .await
                .context("媒体来源未响应。")??,
        };
        if is_redirect(response.status) {
            ensure!(hop < 5, "媒体重定向次数过多。");
            url = net::resolve_mobile(
                response
                    .header(header::LOCATION)
                    .context("媒体重定向缺少目标。")?,
                Some(&url),
            )?;
        } else {
            ensure!(response.identity(), "媒体来源返回不支持的编码。");
            return Ok(response);
        }
    }
    unreachable!("redirect limit is enforced above")
}

/// Only these local categories cross the playback statistics boundary.
/// Never carry a tracker URL, a peer address or a server error string.
#[derive(Debug)]
pub struct TrackerIssue(pub &'static str);

impl std::fmt::Display for TrackerIssue {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "BT Tracker {}", self.0)
    }
}

impl std::error::Error for TrackerIssue {}

#[cfg(target_os = "android")]
type AndroidTracker = fn(&str, &str) -> Result<Vec<u8>, TrackerIssue>;

#[cfg(target_os = "android")]
static ANDROID_TRACKER: OnceLock<AndroidTracker> = OnceLock::new();
#[cfg(target_os = "android")]
static ANDROID_TRACKER_SLOTS: Semaphore = Semaphore::const_new(6);

#[cfg(target_os = "android")]
pub fn set_android_tracker(request: AndroidTracker) {
    let _ = ANDROID_TRACKER.set(request);
}

pub const HTTPS_TRACKERS: [&str; 3] = [
    "https://t1.hloli.org/announce",
    "https://tracker.nekomi.cn/announce",
    "https://tracker.aburaya.live/announce",
];

/// Contacts only the configured HTTPS tracker endpoints; their query encodes binary BT fields.
pub async fn tracker_announce(url: &str, prefer_system_proxy: bool) -> Result<Bytes> {
    let (endpoint, query) = url.split_once('?').context("缺少 BT tracker 参数。")?;
    ensure!(
        HTTPS_TRACKERS.contains(&endpoint)
            && url.len() <= 4096
            && !query.contains(['#', '\\'])
            && !query.chars().any(|c| c.is_whitespace() || c.is_control()),
        "BT tracker 地址无效。"
    );
    let url = Url::parse(url)?;
    tokio::time::timeout(Duration::from_secs(6), async {
        let generation = *NETWORK_GENERATION.borrow();
        let clients = tracker_clients().context(TrackerIssue("connect"))?;
        let route = clients.resolve(&url, prefer_system_proxy).await?;
        ensure!(*NETWORK_GENERATION.borrow() == generation, TrackerIssue("network"));

        // On Android use the platform HTTP stack for the auto mode's first
        // verified loopback CONNECT. The existing retry uses Rust + the VPN.
        #[cfg(target_os = "android")]
        if prefer_system_proxy
            && let net::TrackerRoute::Proxy(proxy) = &route
            && let Some(request) = ANDROID_TRACKER.get()
            // A closing stream may still be unwinding a platform socket.
            // Under load go straight to the cancellable Rust client.
            && let Ok(permit) = ANDROID_TRACKER_SLOTS.try_acquire()
        {
            let (pending, _guard) = oneshot::channel::<()>();
            let proxy = format!("http://{}", proxy.authority().unwrap());
            let result = tokio::task::spawn_blocking(move || {
                let _permit = permit;
                if pending.is_closed() || *NETWORK_GENERATION.borrow() != generation {
                    return Err(TrackerIssue("network"));
                }
                request(url.as_str(), &proxy)
            }).await.context(TrackerIssue("connect"))??;
            ensure!(*NETWORK_GENERATION.borrow() == generation, TrackerIssue("network"));
            ensure!(result.len() <= 16 * 1024, TrackerIssue("body"));
            return Ok(Bytes::from(result));
        }
        let client = clients.client(&url, route).context(TrackerIssue("connect"))?;
        let mut response: Incoming = client
            .get(url)
            .header(header::ACCEPT_ENCODING, "identity")
            .send()
            .await
            .map_err(|error| TrackerIssue(if error.is_timeout() { "timeout" } else { "connect" }))?
            .into();
        ensure!(response.status.is_success(), TrackerIssue("http"));
        ensure!(response.identity(), TrackerIssue("encoding"));
        response.read(16 * 1024, false).await.context(TrackerIssue("body"))
    })
    .await
    .map_err(|_| TrackerIssue("timeout"))?
}

fn video_pts(prefix: &[u8]) -> Option<i64> {
    transport::verify(prefix, false, false).ok()?;
    transport::pts(prefix)
}

async fn send_media(
    write: &mut OwnedWriteHalf,
    mut received: Incoming,
    kind: Kind,
    request: &Request,
    range: Option<Range>,
    duration: Option<Duration>,
    timing: Option<(SegmentTime, Arc<OnceCell<Option<i64>>>)>,
    fault: &MediaFault,
    start_next: impl FnOnce(&Incoming),
) -> Result<()> {
    let head = request.head;
    if received.status == StatusCode::RANGE_NOT_SATISFIABLE
        && let Some(total) = received
            .header(header::CONTENT_RANGE)
            .and_then(|value| value.strip_prefix("bytes */"))
            .and_then(decimal)
    {
        // Only a probe at/past a non-empty resource's EOF can legitimately get 416.
        if !matches!(range, Some(Range::Offset(start, _)) if total > 0 && start >= total) {
            fault.report();
        }
        return reply::unsatisfied(write, total).await;
    }
    let mime = received.mime();
    let safe_type = mime.is_empty()
        || mime.starts_with("video/")
        || mime.starts_with("audio/") && !mime.ends_with("mpegurl")
        || matches!(
            mime.as_str(),
            "application/octet-stream" | "application/mp4" | "binary/octet-stream" | "text/vtt"
        );
    let path = received.url.path().to_ascii_lowercase();
    if !safe_type
        || [".m3u", ".m3u8", ".mpd", ".pls", ".asx", ".xspf", ".smil"]
            .iter()
            .any(|suffix| path.ends_with(suffix))
    {
        return fault.reject(write, "502 Bad Gateway").await;
    }

    let mut length = received.length();
    let mut content_range = None;
    let complete_segment = duration.filter(|_| whole_segment(&received));
    let status = match received.status {
        StatusCode::PARTIAL_CONTENT => {
            let Some((value, size)) = received
                .header(header::CONTENT_RANGE)
                .and_then(|value| Some((value, range?.response_size(value, length)?)))
            else {
                return fault.reject(write, "502 Bad Gateway").await;
            };
            content_range = Some(value.to_owned());
            length = Some(size);
            "206 Partial Content"
        }
        StatusCode::OK => "200 OK",
        code if code.is_client_error() || code.is_server_error() => {
            let status = format!(
                "{} {}",
                code.as_u16(),
                code.canonical_reason().unwrap_or("Upstream Error")
            );
            return fault.reject(write, &status).await;
        }
        _ => return fault.reject(write, "502 Bad Gateway").await,
    };

    // No unrewritten playlists reach the decoder through a disguised media URL.
    let mut front = BytesMut::new();
    let mut delta = 0;
    if !head {
        if kind == Kind::Key {
            let Ok(key) = received.read(16, false).await else {
                return fault.reject(write, "502 Bad Gateway").await;
            };
            if key.len() != 16 || length.is_some_and(|length| length != 16) {
                return fault.reject(write, "502 Bad Gateway").await;
            }
            length = Some(16);
            front.extend_from_slice(&key);
        } else if content_range
            .as_deref()
            .is_none_or(|value| value.starts_with("bytes 0-"))
        {
            while front.len() < 12 || timing.is_some() && front.len() < crate::hls::PROBE {
                match received.next().await {
                    Ok(Some(chunk)) => front.extend_from_slice(&chunk),
                    Ok(None) => break,
                    Err(_) => return fault.reject(write, "502 Bad Gateway").await,
                }
                if timing.is_some()
                    && front.len() >= 3 * transport::PACKET
                    && transport::pts(&front).is_some()
                {
                    break;
                }
            }
            if kind == Kind::Segment && front.is_empty() || is_manifest(&front) {
                return fault.reject(write, "502 Bad Gateway").await;
            }
            if let Some((time, first)) = &timing {
                let actual = video_pts(&front);
                let anchor = first.get_or_init(|| async { actual }).await;
                if let (Some(first), Some(actual)) = (anchor, actual) {
                    delta = transport::clock_delta(
                        actual,
                        *first,
                        time.start.as_secs_f64(),
                        time.marked,
                    );
                }
            }
        }
    }
    if length.is_some_and(|size| front.len() as u64 > size) {
        return fault.reject(write, "502 Bad Gateway").await;
    }
    if timing.is_some()
        && length.is_none()
        && request.range.is_some()
        && !matches!(range, Some(Range::Offset(0, None)))
    {
        // A chunked response has no total to resolve a range against. Only this
        // case needs a whole segment, bounded like the desktop relay.
        while let Some(chunk) = fault.next(&mut received).await? {
            if front.len() + chunk.len() > crate::hls::LARGE {
                return fault.reject(write, "502 Bad Gateway").await;
            }
            front.extend_from_slice(&chunk);
        }
        transport::shift_packets(&mut front, delta);
        return reply::full(write, &mime, &front, request).await;
    }
    if timing.is_some()
        && let Some(total) = length
    {
        let Some((from, to)) = request.bounds(total) else {
            return reply::unsatisfied(write, total).await;
        };
        reply::headers(write, &mime, total, request.range.is_some(), from, to).await?;
        let sample = complete_segment.filter(|_| from == 0 && to + 1 == total);
        return send_ts(write, received, front, delta, from, to, sample, fault).await;
    }
    let mut headers = format!(
        "HTTP/1.1 {status}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
    );
    if !mime.is_empty() {
        write!(headers, "Content-Type: {mime}\r\n")?;
    }
    if let Some(size) = length {
        write!(headers, "Content-Length: {size}\r\n")?;
    }
    if content_range.is_some() || received.header(header::ACCEPT_RANGES) == Some("bytes") {
        headers.push_str("Accept-Ranges: bytes\r\n");
    }
    if let Some(value) = content_range {
        write!(headers, "Content-Range: {value}\r\n")?;
    }
    headers.push_str("\r\n");
    write.write_all(headers.as_bytes()).await?;
    if delta != 0 {
        return send_ts(
            write,
            received,
            front,
            delta,
            0,
            u64::MAX,
            complete_segment,
            fault,
        )
        .await;
    }
    if !head {
        let mut written = front.len() as u64;
        write.write_all(&front).await?;
        if complete_segment.is_some() && written != 0 {
            start_next(&received);
        }
        if kind != Kind::Key {
            while let Some(bytes) = fault.next(&mut received).await? {
                written += bytes.len() as u64;
                fault.check_length(length.is_none_or(|size| written <= size))?;
                write.write_all(&bytes).await?;
            }
        }
        fault.check_length(length.is_none_or(|size| written == size))?;
        if let Some(duration) = complete_segment.filter(|_| written != 0) {
            received.finish_segment(duration.as_secs_f64(), written);
        }
    }
    Ok(())
}

fn whole_segment(received: &Incoming) -> bool {
    match received.status {
        StatusCode::OK => !received.headers.contains_key(header::CONTENT_RANGE),
        StatusCode::PARTIAL_CONTENT => received
            .content_range()
            .is_some_and(|range| range.from == 0 && range.to + 1 == range.total),
        _ => false,
    }
}

async fn send_ts(
    write: &mut OwnedWriteHalf,
    mut received: Incoming,
    mut pending: BytesMut,
    delta: i64,
    from: u64,
    to: u64,
    duration: Option<Duration>,
    fault: &MediaFault,
) -> Result<()> {
    let mut offset = 0;
    let mut eof = false;
    loop {
        // HTTP chunks can split any of the 188 bytes of a transport packet.
        let count = if eof || delta == 0 {
            pending.len()
        } else {
            pending.len() / transport::PACKET * transport::PACKET
        };
        let mut chunk = pending.split_to(count);
        transport::shift_packets(&mut chunk, delta);
        let end = offset + count as u64;
        if end > from {
            let begin = from.saturating_sub(offset) as usize;
            let limit = (to.saturating_add(1).min(end) - offset) as usize;
            write.write_all(&chunk[begin..limit]).await?;
        }
        offset = end;
        if end > to || eof {
            break;
        }
        match fault.next(&mut received).await? {
            Some(data) => pending.extend_from_slice(&data),
            None => eof = true,
        }
    }
    fault.check_length(to == u64::MAX || offset > to)?;
    if let Some(duration) = duration {
        received.finish_segment(duration.as_secs_f64(), offset);
    }
    Ok(())
}

#[derive(Clone, Copy)]
enum Range {
    Offset(u64, Option<u64>),
    Suffix(u64),
}

fn decimal(value: &str) -> Option<u64> {
    if value.bytes().all(|byte| byte.is_ascii_digit()) {
        value.parse().ok()
    } else {
        None
    }
}

impl Range {
    fn parse(value: &str) -> Option<Self> {
        let (begin, end) = value.strip_prefix("bytes=")?.split_once('-')?;
        if begin.is_empty() {
            return decimal(end).filter(|end| *end > 0).map(Self::Suffix);
        }
        let begin = decimal(begin)?;
        let end = if end.is_empty() {
            None
        } else {
            Some(decimal(end)?)
        };
        end.is_none_or(|end| end >= begin)
            .then_some(Self::Offset(begin, end))
    }

    fn response_size(self, value: &str, length: Option<u64>) -> Option<u64> {
        let (bounds, total) = value.strip_prefix("bytes ")?.split_once('/')?;
        let (begin, end) = bounds.split_once('-')?;
        let begin = decimal(begin)?;
        let end = decimal(end)?;
        let size = end.checked_sub(begin)?.checked_add(1)?;
        let total = if total == "*" {
            None
        } else {
            Some(decimal(total)?)
        };
        if length.is_some_and(|length| length != size) || total.is_some_and(|total| end >= total) {
            return None;
        }
        let matches = match self {
            Self::Offset(start, None) => start == begin && total.is_none_or(|t| end == t - 1),
            Self::Offset(start, Some(last)) => {
                start == begin && total.map_or(end <= last, |t| end == last.min(t - 1))
            }
            Self::Suffix(count) => total.map_or(size <= count, |t| {
                end == t - 1 && begin == t.saturating_sub(count)
            }),
        };
        matches.then_some(size)
    }
}

fn is_manifest(bytes: &[u8]) -> bool {
    let text = String::from_utf8_lossy(&bytes[..bytes.len().min(12)]);
    let text = text
        .trim_start_matches('\u{feff}')
        .trim_start()
        .to_ascii_lowercase();
    [
        "#extm3u",
        "<?xml",
        "<mpd",
        "<asx",
        "<playlist",
        "<smil",
        "<html",
        "<!doctype",
        "[playlist]",
        "https://",
        "http://",
        "file://",
    ]
    .iter()
    .any(|prefix| text.starts_with(prefix))
}

#[cfg(test)]
#[path = "mobile_tests.rs"]
mod tests;
