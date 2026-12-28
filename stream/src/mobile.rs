use std::collections::HashMap;
use std::fmt::Write as _;
use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};
use bytes::{Bytes, BytesMut};
use http::{Method, StatusCode, Uri, header};
use reqwest::Client;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::OwnedWriteHalf;
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::cache::Cache;
use crate::net::{self, Incoming, Mode, Origin, Use};
use crate::relay::{self, Request, reply};

pub use crate::net::{WebSeedRoute, public_webseed_answers, trusted_webseed, webseed_route};

#[path = "mobile_hls.rs"]
mod hls;

type VpnCheck = fn(IpAddr) -> bool;
type ProxyCheck = fn(&str) -> Option<String>;
static VPN_CHECK: Mutex<Option<VpnCheck>> = Mutex::new(None);
static NETWORK_GENERATION: AtomicU64 = AtomicU64::new(0);
static TRACKER_CLIENT: Mutex<Option<Client>> = Mutex::new(None);
static MEDIA_ORIGIN: Mutex<Option<Arc<Origin>>> = Mutex::new(None);
static PROXY_CHECK: Mutex<Option<ProxyCheck>> = Mutex::new(None);

pub fn set_system_proxy_check(check: ProxyCheck) {
    *PROXY_CHECK.lock().unwrap() = Some(check);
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
    let mut client = TRACKER_CLIENT.lock().unwrap();
    client.take();
    MEDIA_ORIGIN.lock().unwrap().take();
    NETWORK_GENERATION.fetch_add(1, Ordering::Release);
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

// This client is reserved for the three fixed HTTPS trackers. Media
// origins always use Origin, including direct DNS and the HLS allowlist.
fn playback_client() -> Result<Client> {
    let mut client = TRACKER_CLIENT.lock().unwrap();
    if let Some(client) = client.as_ref() {
        return Ok(client.clone());
    }
    let next = net::guarded_client(true, true)?;
    *client = Some(next.clone());
    Ok(next)
}

/// A handle owns the loopback listener and its in-flight requests.
pub struct Relay {
    pub url: String,
    cancel: CancellationToken,
    issue: Arc<OnceLock<String>>,
}

impl Relay {
    pub fn probe_issue(&self) -> Option<&str> {
        self.issue.get().map(String::as_str)
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
enum Kind {
    File,
    Playlist,
    Segment,
    Key,
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct Resource {
    kind: Kind,
    url: Url,
}

impl Resource {
    fn name(&self, index: usize) -> String {
        let extension = match self.kind {
            Kind::Playlist => ".m3u8".to_owned(),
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
    url_chars: usize,
}

struct Playlist {
    url: Url,
    body: Bytes,
}

struct Session {
    vod_only: bool,
    issue: Arc<OnceLock<String>>,
    address: SocketAddr,
    prefix: String,
    cancel: CancellationToken,
    slots: Semaphore,
    resources: Mutex<Resources>,
    playlists: Arc<Cache<(Url, u64), Playlist>>,
}

/// Bind a playback address from an entered Tokio runtime without fetching the source.
pub fn open(url: &str, hls: bool, vod_only: bool) -> Result<Relay> {
    open_with_mode(url, hls, vod_only, "system")
}

/// The root route governs every rewritten child, including redirects and
/// encryption keys. Eligibility for a proxy or VPN is checked on every host.
pub fn open_with_mode(url: &str, hls: bool, vod_only: bool, mode: &str) -> Result<Relay> {
    let mode = match mode {
        "system" => Mode::System,
        "auto" => Mode::Auto,
        "direct" => Mode::Direct,
        _ => return Err(anyhow!("未知媒体线路。")),
    };
    open_relay(url, hls, vod_only, move |url, method, range, kind| {
        fetch(url, method, range, mode, kind)
    })
}

#[cfg(test)]
fn open_with<F, T>(url: &str, hls: bool, vod_only: bool, upstream: F) -> Result<Relay>
where
    F: Fn(Url, Method, Option<String>) -> T + Copy + Send + 'static,
    T: Future<Output = Result<Incoming>> + Send + 'static,
{
    open_relay(url, hls, vod_only, move |url, method, range, _| upstream(url, method, range))
}

fn open_relay<F, T>(url: &str, hls: bool, vod_only: bool, upstream: F) -> Result<Relay>
where
    F: Fn(Url, Method, Option<String>, Kind) -> T + Copy + Send + 'static,
    T: Future<Output = Result<Incoming>> + Send + 'static,
{
    let root = Resource {
        kind: if hls { Kind::Playlist } else { Kind::File },
        url: net::resolve_mobile(url, None)?,
    };
    let (listener, address, token) = relay::bind()?;
    let prefix = format!("/{token}/");
    let name = root.name(0);
    let url = format!("http://{address}{prefix}{name}");
    let cancel = CancellationToken::new();
    let issue = Arc::new(OnceLock::new());
    let session = Arc::new(Session {
        vod_only,
        issue: issue.clone(),
        address,
        prefix,
        cancel: cancel.clone(),
        slots: Semaphore::new(16),
        resources: Mutex::new(Resources {
            url_chars: root.url.as_str().len(),
            names: HashMap::from([(root.clone(), name.clone())]),
            entries: HashMap::from([(name, root)]),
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
    Ok(Relay { url, cancel, issue })
}

impl Session {
    async fn serve<F, T>(
        &self,
        request: Request,
        write: &mut OwnedWriteHalf,
        upstream: F,
    ) -> Result<()>
    where
        F: Fn(Url, Method, Option<String>, Kind) -> T + Send + 'static,
        T: Future<Output = Result<Incoming>> + Send + 'static,
    {
        let entry = self
            .resources
            .lock()
            .unwrap()
            .entries
            .get(request.path.strip_prefix(&self.prefix).unwrap_or_default())
            .cloned();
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
            Kind::Playlist => "播放清单",
            Kind::Key => "分片密钥",
            Kind::Segment => "视频分片",
            Kind::File => "视频文件",
        };
        let kind = entry.kind;
        let request_upstream = move |url, method, range| async move {
            let result = upstream(url, method, range, kind).await;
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
        if entry.kind == Kind::Playlist {
            let key = (
                entry.url.clone(),
                NETWORK_GENERATION.load(Ordering::Acquire),
            );
            let fetched = self.playlists.load(key, async move || {
                let mut received = request_upstream(entry.url, Method::GET, None).await?;
                ensure!(
                    received.status == StatusCode::OK,
                    "播放源返回 HTTP {}。",
                    received.status
                );
                let body = received.read(hls::LIMIT, false).await?;
                Ok(Playlist {
                    url: received.url,
                    body,
                })
            });
            let bytes = async {
                let data = fetched?.get().await?;
                self.rewrite_playlist(&data.body, &data.url)
            }
            .await;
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
                Err(_) => {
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
        let received = request_upstream(entry.url, method, request.range).await;
        let Ok(received) = received else {
            return reply::empty(write, "502 Bad Gateway").await;
        };
        send_media(write, received, entry.kind, request.head, range).await
    }

    fn rewrite_playlist(&self, body: &[u8], base: &Url) -> Result<String> {
        let mut resources = self.resources.lock().unwrap();
        let mut staged = HashMap::new();
        let mut total = resources.url_chars;
        let mut local = |reference: &str, kind| {
            let key = Resource {
                kind,
                url: net::resolve_mobile(reference, Some(base))?,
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
            Ok(format!("http://{}{}{name}", self.address, self.prefix))
        };
        let rewritten = hls::rewrite(body, self.vod_only, &mut local)?;
        for (resource, name) in staged {
            resources.entries.insert(name.clone(), resource.clone());
            resources.names.insert(resource, name);
        }
        resources.url_chars = total;
        Ok(rewritten)
    }
}

async fn fetch(
    url: Url,
    method: Method,
    range: Option<String>,
    mode: Mode,
    kind: Kind,
) -> Result<Incoming> {
    let usage = match kind {
        Kind::Playlist => Use::Text,
        Kind::Segment | Kind::Key => Use::Segment,
        Kind::File => Use::File,
    };
    follow_redirects(url, |url| {
        let method = method.clone();
        let range = range.as_deref();
        async move {
            media_origin()?.send_request(&url, mode, method, range, None, usage).await
        }
    })
    .await
}

async fn follow_redirects<F, T>(mut url: Url, send: F) -> Result<Incoming>
where
    F: Fn(Url) -> T,
    T: Future<Output = Result<Incoming>>,
{
    let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
    for hop in 0..=5 {
        let response = tokio::time::timeout_at(deadline, send(url.clone()))
            .await
            .context("媒体来源未响应。")??;
        if matches!(response.status.as_u16(), 301 | 302 | 303 | 307 | 308) {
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

pub const HTTPS_TRACKERS: [&str; 3] = [
    "https://t1.hloli.org/announce",
    "https://tracker.nekomi.cn/announce",
    "https://tracker.aburaya.live/announce",
];

/// Contacts only the configured HTTPS tracker endpoints; their query encodes binary BT fields.
pub async fn tracker_announce(url: &str) -> Result<Bytes> {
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
        let direct = playback_client()?
            .get(url.clone())
            .header(header::ACCEPT_ENCODING, "identity")
            .send()
            .await;
        let mut response: Incoming = match direct {
            Ok(response) => response.into(),
            Err(error) if net::tracker_fake_ip_error(&error) => net::tracker_system_proxy(&url)
                .await?
                .context("BT Tracker 地址未通过代理校验。")?,
            Err(_) => return Err(anyhow!("无法连接 BT tracker。")),
        };
        ensure!(
            response.status.is_success() && response.identity(),
            "BT tracker 返回 HTTP {} 或不支持的数据编码。",
            response.status
        );
        response.read(16 * 1024, false).await
    })
    .await
    .map_err(|_| anyhow!("BT Tracker 请求超时。"))?
}

async fn send_media(
    write: &mut OwnedWriteHalf,
    mut received: Incoming,
    kind: Kind,
    head: bool,
    range: Option<Range>,
) -> Result<()> {
    if received.status == StatusCode::RANGE_NOT_SATISFIABLE
        && let Some(total) = received
            .header(header::CONTENT_RANGE)
            .and_then(|value| value.strip_prefix("bytes */"))
            .and_then(decimal)
    {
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
        return reply::empty(write, "502 Bad Gateway").await;
    }

    let mut length = received.length();
    let mut content_range = None;
    let status = match received.status {
        StatusCode::PARTIAL_CONTENT => {
            let Some((value, size)) = received
                .header(header::CONTENT_RANGE)
                .and_then(|value| Some((value, range?.response_size(value, length)?)))
            else {
                return reply::empty(write, "502 Bad Gateway").await;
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
            return reply::empty(write, &status).await;
        }
        _ => return reply::empty(write, "502 Bad Gateway").await,
    };

    // No unrewritten playlists reach the decoder through a disguised media URL.
    let mut front = BytesMut::new();
    if !head {
        if kind == Kind::Key {
            let Ok(key) = received.read(16, false).await else {
                return reply::empty(write, "502 Bad Gateway").await;
            };
            if key.len() != 16 || length.is_some_and(|length| length != 16) {
                return reply::empty(write, "502 Bad Gateway").await;
            }
            length = Some(16);
            front.extend_from_slice(&key);
        } else if content_range
            .as_deref()
            .is_none_or(|value| value.starts_with("bytes 0-"))
        {
            while front.len() < 12 {
                match received.next().await {
                    Ok(Some(chunk)) => front.extend_from_slice(&chunk),
                    Ok(None) => break,
                    Err(_) => return reply::empty(write, "502 Bad Gateway").await,
                }
            }
            if is_manifest(&front) {
                return reply::empty(write, "502 Bad Gateway").await;
            }
        }
    }
    if length.is_some_and(|size| front.len() as u64 > size) {
        return reply::empty(write, "502 Bad Gateway").await;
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
    if !head {
        let mut written = front.len() as u64;
        write.write_all(&front).await?;
        if kind != Kind::Key {
            while let Some(bytes) = received.next().await? {
                written += bytes.len() as u64;
                ensure!(
                    length.is_none_or(|size| written <= size),
                    "媒体响应超过声明长度。"
                );
                write.write_all(&bytes).await?;
            }
        }
        ensure!(
            length.is_none_or(|size| written == size),
            "媒体响应长度不符。"
        );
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
