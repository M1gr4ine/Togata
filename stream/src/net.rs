use std::collections::HashMap;
use std::future::Future;
use std::net::{IpAddr, SocketAddr, SocketAddrV4};
use std::sync::{Arc, Mutex, OnceLock};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail, ensure};
use bytes::{Bytes, BytesMut};
use http::{HeaderMap, Method, StatusCode, Uri, header};
#[cfg(not(windows))]
use hyper_util::client::proxy::matcher::Matcher;
use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use reqwest::{Client, Proxy};
use serde::Deserialize;
use url::{Host, Url};

use crate::Settings;
use crate::protection::Plan;

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    System,
    Auto,
    Direct,
    #[serde(skip)]
    Proxy,
    #[serde(skip)]
    Fixed {
        proxy: SocketAddrV4,
        check_system: bool,
    },
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct PolicyBlocked(pub &'static str);

impl std::fmt::Display for PolicyBlocked {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str(self.0)
    }
}

impl std::error::Error for PolicyBlocked {}

pub fn resolve(raw: &str, base: Option<&Url>) -> Result<Url> {
    resolve_https(raw, base, 4096, false)
}

pub fn resolve_mobile(raw: &str, base: Option<&Url>) -> Result<Url> {
    resolve_https(raw, base, 8192, true)
}

fn resolve_https(raw: &str, base: Option<&Url>, limit: usize, mobile: bool) -> Result<Url> {
    let bad_url = || anyhow!(PolicyBlocked("播放源必须使用公开 HTTPS 域名和默认端口。"));
    ensure!(
        !raw.is_empty()
            && raw.len() <= limit
            && !raw.contains(['\\', '#'])
            && !raw.contains("{$")
            && !raw.chars().any(|c| c.is_control() || c.is_whitespace()),
        bad_url()
    );
    // Check the original authority before URL normalization drops empty
    // userinfo or an empty port. A URL inside a signed query is not a host.
    let reference = if raw
        .get(..6)
        .is_some_and(|s| s.eq_ignore_ascii_case("https:"))
    {
        ensure!(raw[6..].starts_with("//"), bad_url());
        &raw[6..]
    } else {
        raw
    };
    if let Some(rest) = reference.strip_prefix("//") {
        let authority = rest.split(['/', '?']).next().unwrap();
        ensure!(
            !authority.is_empty() && !authority.contains('@') && !authority.ends_with(':'),
            bad_url()
        );
    }
    let url = match base {
        Some(base) => base.join(raw),
        None => Url::parse(raw),
    }
    .map_err(|_| bad_url())?;
    ensure!(
        url.scheme() == "https"
            && url.port().is_none()
            && url.username().is_empty()
            && url.password().is_none()
            && url.fragment().is_none()
            && url.as_str().len() <= limit
            && !percent_encoding::percent_decode_str(url.as_str()).any(|b| b.is_ascii_control()),
        bad_url()
    );
    let host = match url.host() {
        Some(Host::Domain(host)) => host,
        Some(Host::Ipv4(addr)) if mobile && public_address(addr.into()) => return Ok(url),
        Some(Host::Ipv6(addr)) if mobile && public_address(addr.into()) => return Ok(url),
        _ => return Err(bad_url()),
    };
    let host = host.strip_suffix('.').unwrap_or(host);
    let Some((_, tld)) = host.rsplit_once('.') else {
        return Err(bad_url());
    };
    ensure!(
        host.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
            && !host.split('.').any(str::is_empty)
            && !matches!(
                tld,
                "local"
                    | "localhost"
                    | "localdomain"
                    | "internal"
                    | "lan"
                    | "home"
                    | "arpa"
                    | "onion"
            ),
        bad_url()
    );
    Ok(url)
}

pub(crate) fn public_address(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => !matches!(
            ip.octets(),
            [0 | 10 | 127 | 224..=255, ..]
                | [100, 64..=127, ..]
                | [169, 254, ..]
                | [172, 16..=31, ..]
                | [192, 168, ..]
                | [192, 0, 0 | 2, _]
                | [192, 88, 99, _]
                | [198, 18 | 19, ..]
                | [198, 51, 100, _]
                | [203, 0, 113, _]
        ),
        IpAddr::V6(ip) => {
            if let Some(ip) = ip.to_ipv4_mapped() {
                return public_address(ip.into());
            }
            let [first, second, ..] = ip.segments();
            (0x2000..=0x3fff).contains(&first)
                && first != 0x2002
                && !(first == 0x2001 && (second <= 0x01ff || second == 0x0db8))
                && first != 0x3fff
        }
    }
}

#[derive(Debug)]
pub(crate) struct FakeIpError;

impl std::fmt::Display for FakeIpError {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str("播放源域名解析为 Fake-IP，当前线路无法安全连接。")
    }
}

impl std::error::Error for FakeIpError {}

pub(crate) fn fake_ip(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => matches!(ip.octets(), [198, 18 | 19, ..]),
        IpAddr::V6(ip) => matches!(ip.segments(), [0x2001, 2, 0, ..]),
    }
}

fn only_fake_ips(addresses: &[SocketAddr]) -> bool {
    !addresses.is_empty() && addresses.iter().all(|addr| fake_ip(addr.ip()))
}

pub fn public_answers(answers: &[SocketAddr]) -> bool {
    !answers.is_empty() && answers.iter().all(|a| public_address(a.ip()))
}

fn routed_answers(
    answers: &[SocketAddr],
    vpn_routes: impl Fn(IpAddr) -> bool,
) -> Result<Vec<SocketAddr>> {
    if public_answers(answers) {
        return Ok(answers.to_vec());
    }
    if only_fake_ips(answers) {
        let routed: Vec<_> = answers
            .iter()
            .copied()
            .filter(|addr| vpn_routes(addr.ip()))
            .collect();
        ensure!(!routed.is_empty(), FakeIpError);
        return Ok(routed);
    }
    bail!(PolicyBlocked(
        "播放源解析包含非公网地址，已拦截访问，请换线或检查网络与 DNS 设置。"
    ))
}

fn desktop_tunnel_allowed(
    mode: Mode,
    url: &Url,
    usage: Use,
    current_proxy: bool,
    proxy_available: bool,
) -> bool {
    matches!(mode, Mode::Auto | Mode::System)
        && url.scheme() == "https"
        && url.port_or_known_default() == Some(443)
        && url.host_str().is_some_and(|host| bundled_media_host(host, usage))
        && !current_proxy
        && !proxy_available
}

pub(crate) fn guarded_client(mobile: bool, tunnel: bool) -> Result<Client> {
    let builder = Origin::client();
    let builder = if mobile {
        builder
            .connect_timeout(Duration::from_secs(8))
            .read_timeout(Duration::from_secs(25))
    } else {
        builder
    };
    builder
        .dns_resolver(Arc::new(GuardedDns {
            tunnel,
            ..GuardedDns::default()
        }))
        .build()
        .context("无法初始化 HTTPS 客户端。")
}

async fn lookup(host: &str) -> Result<Vec<SocketAddr>> {
    if let Ok(ip) = host.trim_matches(['[', ']']).parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(ip, 0)]);
    }
    Ok(tokio::net::lookup_host((host, 0))
        .await
        .context("播放源域名解析失败。")?
        .collect())
}

// Exact public HTTPS origins used by the built-in VOD catalogues.
// Neither an API response nor a redirect can extend this list. The two
// numbered CDNs have separate hosts for playlists and transport streams.
fn bundled_hls_host(host: &str, usage: Use) -> bool {
    if !matches!(usage, Use::Text | Use::Segment) {
        return false;
    }
    let Some((label, domain)) = host.split_once('.') else {
        return false;
    };
    match domain {
        "modujx10.com" | "modujx11.com" | "modujx12.com" | "modujx13.com" | "modujx14.com"
        | "modujx15.com" | "modujx16.com" | "modujx17.com" => {
            label == "play" || usage == Use::Segment && label == "bf"
        }
        "rstu6.com" | "qqqrst.com" | "rstuuv.com" | "tscjzy.com" => {
            let prefix = if domain == "tscjzy.com" {
                if usage != Use::Segment {
                    return false;
                }
                "snv"
            } else {
                "v"
            };
            matches!(
                label.strip_prefix(prefix),
                Some(
                    "1" | "2"
                        | "3"
                        | "4"
                        | "5"
                        | "6"
                        | "7"
                        | "8"
                        | "9"
                        | "10"
                        | "11"
                        | "12"
                        | "13"
                        | "14"
                        | "15"
                )
            )
        }
        _ => matches!(
            host,
            "pic1.mgzywpic.com"
                | "svip.mgzywbofang.com"
                | "svip.mgzytv.com"
                | "vip.ffzy-online.com"
                | "vip.ffzy-online1.com"
                | "vip.ffzy-online2.com"
                | "vip.ffzy-online3.com"
                | "vip.ffzy-online5.com"
                | "super.ffzy-online6.com"
                | "vip.ffzy-play.com"
                | "vip.ffzy-play1.com"
                | "vip.ffzy-play5.com"
                | "vip.ffzy-play6.com"
                | "vip.ffzy-play7.com"
                | "vip.ffzy-play9.com"
                | "vip.ffzy-play10.com"
                | "vip.ffzy-plays.com"
                | "vod.ffzy-bofang.com"
                | "vod.ffzy-plays50.com"
                | "setup.ffzy-ting.com"
                | "vod.feifei-kan.com"
                | "vod.feifei-online.com"
                | "svip.feifei-play.com"
                | "vod.guoluche.com"
                | "vod1.maowushi.com"
                | "vod.360zyx.vip"
                | "cdn1.ryplay1.com"
                | "cdn7.ryplay7.com"
                | "svip.ryiplay18.com"
                | "svip.ryiplay19.com"
                | "svip.ryplay14.com"
                | "svip.dyttplay1.com"
                | "vip.dytt-film.com"
                | "vip.dytt-cine.com"
                | "vip.dytt-cinema.com"
                | "vip.dytt-network.com"
                | "vip.dytt-see.com"
                | "ukzy.ukubf3.com"
                | "ukzy.ukubf4.com"
                | "ukzyvod3.ukubf5.com"
                | "cdn.yzzy28-play.com"
                | "cdn.yzzy32-play.com"
                | "cdn1.yzzyhd-play.com"
                | "yzzy.play-cdn8.com"
        ),
    }
}

// The loopback HTTP proxy receives the original host via CONNECT, never
// a synthetic address. Direct requests still require a public IP.
fn bundled_media_host(host: &str, usage: Use) -> bool {
    matches!(
        host,
        "assets.science.nasa.gov"
            | "images-assets.nasa.gov"
            | "upload.wikimedia.org"
            | "archive.org"
            | "video.blender.org"
    ) || bundled_hls_host(host, usage)
}

fn loopback_connect(proxy: &Uri, allow_ipv4_range: bool) -> bool {
    proxy.host().is_some_and(|host| {
        // Local proxies such as Clash can register any address in 127/8.
        host == "127.0.0.1"
            || allow_ipv4_range && host.parse::<std::net::Ipv4Addr>().is_ok_and(|ip| ip.is_loopback())
            || host.strip_prefix('[')
                .and_then(|value| value.strip_suffix(']'))
                .and_then(|value| value.parse::<std::net::Ipv6Addr>().ok())
                .is_some_and(|ip| ip.is_loopback())
    })
        && matches!(proxy.scheme_str(), Some("http" | "https"))
        && proxy.authority().is_some_and(|a| {
            a.as_str() == a.host() || a.port_u16().is_some_and(|port| port > 0)
        })
        && proxy.authority().is_some_and(|a| !a.as_str().contains('@'))
        && proxy.path() == "/" && proxy.query().is_none()
}

// Only named public file services can use synthetic DNS for WebSeed. Neither
// a tracker, a torrent nor a user-provided URL can extend the set of hosts.
pub fn trusted_webseed(url: &Url) -> bool {
    url.scheme() == "https"
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
        && matches!(url.host_str(), Some(
            "webtorrent.io" | "download.blender.org" | "video.blender.org"
            | "archive.org" | "upload.wikimedia.org" | "images-assets.nasa.gov"
            | "assets.science.nasa.gov"
        ))
}

pub enum WebSeedRoute {
    Direct,
    SystemProxy(String),
    Tunnel(Vec<SocketAddr>),
}

pub use public_answers as public_webseed_answers;

fn checked_webseed_route(
    answers: &[SocketAddr],
    proxy: Option<&Uri>,
    routed: impl Fn(IpAddr) -> bool,
) -> Option<WebSeedRoute> {
    let public = public_webseed_answers(answers);
    if !(public || only_fake_ips(answers)) {
        return None;
    }
    if let Some(proxy) = proxy {
        return loopback_connect(proxy, true).then(|| WebSeedRoute::SystemProxy(proxy.to_string()));
    }
    if public {
        return Some(WebSeedRoute::Direct);
    }
    let pinned: Vec<_> = answers.iter().copied().filter(|a| routed(a.ip())).collect();
    (!pinned.is_empty()).then_some(WebSeedRoute::Tunnel(pinned))
}

/// Consult the platform only for a trusted HTTPS origin with either all
/// public or all synthetic answers. Never send paths or queries into PAC.
pub async fn webseed_route(url: &Url, answers: &[SocketAddr]) -> Option<WebSeedRoute> {
    if !trusted_webseed(url)
        || !(public_webseed_answers(answers) || only_fake_ips(answers))
    {
        return None;
    }
    let origin: Uri = url.origin().ascii_serialization().parse().ok()?;
    let choices = Origin::network_only().ok()?.system_choices(&origin).await.ok()?;
    let proxy = choices.first()?.as_ref();
    checked_webseed_route(answers, proxy, crate::mobile::vpn_routes)
}

// Tracker addresses are fixed by the application, and a synthetic DNS answer
// is passed only to a configured loopback HTTP(S) CONNECT proxy.
fn fixed_tracker_endpoint(url: &Url) -> bool {
    url.as_str()
        .split_once('?')
        .is_some_and(|(endpoint, _)| crate::mobile::HTTPS_TRACKERS.contains(&endpoint))
}

fn tracker_fake_ip_proxy(url: &Url, proxy: &Uri, addresses: &[SocketAddr]) -> bool {
    fixed_tracker_endpoint(url)
        && loopback_connect(proxy, true)
        && only_fake_ips(addresses)
}

// Some VPNs pair a synthetic A record with a Mihomo ULA.
// A ULA is never a connection target or permission to delegate DNS.
fn tracker_ipv4_candidates(answers: &[SocketAddr]) -> Option<Vec<SocketAddr>> {
    let mut v4 = Vec::new();
    let mut ula = false;
    for &address in answers {
        match address.ip() {
            IpAddr::V4(_) if fake_ip(address.ip()) => {
                if !v4.contains(&address) {
                    v4.push(address);
                }
            }
            IpAddr::V6(ip) if matches!(ip.segments(), [0xfdfe, 0xdcba, 0x9876, 0, ..]) => ula = true,
            _ => return None,
        }
    }
    (ula && !v4.is_empty()).then_some(v4)
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum TrackerRoute {
    Pinned(Vec<SocketAddr>),
    Proxy(Uri),
}

pub(crate) struct TrackerClients {
    origin: Origin,
    direct: Mutex<HashMap<String, (Vec<SocketAddr>, Client)>>,
}

impl TrackerClients {
    pub(crate) fn new() -> Result<Self> {
        Ok(Self { origin: Origin::network_only()?, direct: Mutex::new(HashMap::new()) })
    }

    async fn route(
        &self,
        url: &Url,
        answers: &[SocketAddr],
        prefer_system_proxy: bool,
        routed: impl Fn(IpAddr) -> bool,
        ipv4: impl Future<Output = Option<Vec<std::net::Ipv4Addr>>>,
    ) -> Result<TrackerRoute> {
        ensure!(fixed_tracker_endpoint(url), "BT Tracker 地址无效");
        let v4 = match routed_answers(answers, |ip| !prefer_system_proxy && routed(ip)) {
            Ok(addresses) => return Ok(TrackerRoute::Pinned(addresses)),
            Err(error) if error.is::<FakeIpError>() => None,
            Err(error) => Some(tracker_ipv4_candidates(answers).ok_or(error)?),
        };
        // Keep the binary announce query out of system proxy selection.
        let origin: Uri = url.origin().ascii_serialization().parse()?;
        let choices = self.origin.system_choices(&origin).await?;
        let proxy = choices.first().context("系统未设置可用的 BT Tracker 代理")?;
        if let Some(v4) = v4 {
            let mut checked = ipv4.await.context("无法核对 BT Tracker 的 IPv4 地址")?;
            checked.sort_unstable();
            checked.dedup();
            ensure!(
                checked.len() == v4.len()
                    && v4.iter().all(|a| checked.iter().any(|ip| IpAddr::V4(*ip) == a.ip())),
                "BT Tracker 两次解析的 IPv4 地址不一致"
            );
            let verified = routed_answers(&v4, routed)?;
            if let Some(proxy) = proxy {
                // Only delegate the fixed hostname after all A records also
                // pass the VPN route check. Never connect to the ULA.
                ensure!(verified.len() == v4.len() && tracker_fake_ip_proxy(url, proxy, &verified),
                    "BT Tracker 代理或地址不符合安全要求");
                return Ok(TrackerRoute::Proxy(proxy.clone()));
            }
            return Ok(TrackerRoute::Pinned(verified));
        }
        if let Some(proxy) = proxy {
            ensure!(tracker_fake_ip_proxy(url, proxy, answers), "BT Tracker 代理或地址不符合安全要求");
            return Ok(TrackerRoute::Proxy(proxy.clone()));
        }
        ensure!(prefer_system_proxy, "未能确认 BT Tracker 的 VPN 路由");
        Ok(TrackerRoute::Pinned(routed_answers(answers, routed)?))
    }

    // Reuse connections only while the same checked addresses apply.
    pub(crate) fn pinned(&self, host: &str, addresses: Vec<SocketAddr>) -> Result<Client> {
        let mut clients = self.direct.lock().unwrap();
        if let Some((previous, client)) = clients.get(host) && previous == &addresses {
            return Ok(client.clone());
        }
        let client = Origin::client().resolve_to_addrs(host, &addresses).build()?;
        clients.insert(host.to_owned(), (addresses, client.clone()));
        Ok(client)
    }

    pub(crate) async fn resolve(&self, url: &Url, prefer_system_proxy: bool) -> Result<TrackerRoute> {
        use crate::mobile::TrackerIssue;
        ensure!(fixed_tracker_endpoint(url), "BT Tracker 地址无效");
        let host = url.host_str().context("BT Tracker 缺少主机名")?;
        let answers = lookup(host).await.context(TrackerIssue("dns"))?;
        self.route(
            url, &answers, prefer_system_proxy, crate::mobile::vpn_routes,
            crate::mobile::tracker_ipv4(host),
        ).await.context(TrackerIssue("route"))
    }

    pub(crate) fn client(&self, url: &Url, route: TrackerRoute) -> Result<Client> {
        let host = url.host_str().context("BT Tracker 缺少主机名")?;
        match route {
            TrackerRoute::Pinned(addresses) => self.pinned(host, addresses),
            TrackerRoute::Proxy(proxy) => self.origin.proxy_client(Some(&proxy), host),
        }
    }
}

fn approve_proxy(host: &str, proxy: &Uri, addresses: &[SocketAddr], usage: Use) -> Result<()> {
    if public_answers(addresses) {
        return Ok(());
    }
    ensure!(
        only_fake_ips(addresses),
        PolicyBlocked("代理目标含非公开地址。")
    );
    ensure!(
        bundled_media_host(host, usage) && loopback_connect(proxy, bundled_hls_host(host, usage)),
        FakeIpError
    );
    Ok(())
}

#[derive(Default)]
struct GuardedDns {
    trusted_proxy_host: Option<String>,
    tunnel: bool,
}

impl Resolve for GuardedDns {
    fn resolve(&self, name: Name) -> Resolving {
        let trusted = self.trusted_proxy_host.as_ref().is_some_and(|proxy| {
            proxy
                .trim_end_matches('.')
                .eq_ignore_ascii_case(name.as_str().trim_end_matches('.'))
        });
        let tunnel = self.tunnel;
        Box::pin(async move {
            let host = name.as_str();
            if trusted {
                let addresses = tokio::net::lookup_host((host, 0))
                    .await
                    .map_err(|error| std::io::Error::new(std::io::ErrorKind::NotFound, error))?
                    .collect::<Vec<_>>();
                return Ok(Box::new(addresses.into_iter()) as Addrs);
            }
            let answers = lookup(host).await?;
            let addresses = routed_answers(&answers, |ip| tunnel && crate::mobile::vpn_routes(ip))
            // Automatic routing recognizes FakeIpError by type in reqwest's
            // source chain. The default anyhow-to-Box conversion hides it.
            .map_err(anyhow::Error::reallocate_into_boxed_dyn_error_without_backtrace)?;
            Ok(Box::new(addresses.into_iter()) as Addrs)
        })
    }
}

#[derive(Default)]
struct Sample {
    measured: Option<(Instant, Duration)>,
    failed: Option<Instant>,
}

impl Sample {
    fn due(&self, now: Instant) -> bool {
        if let Some(failed) = self.failed {
            return now.duration_since(failed) >= Duration::from_secs(60);
        }
        self.measured
            .is_none_or(|(last, _)| now.duration_since(last) >= Duration::from_secs(300))
    }
}

#[derive(Default)]
struct Route {
    system: Sample,
    direct: Sample,
    sampling: bool,
    retry: Option<Instant>,
    segments: Arc<Mutex<SegmentRates>>,
}

// Per-relay decoder sample. Watermarks use wall time, including during 2× hold.
#[derive(Clone, Copy)]
pub(crate) struct PlaybackBuffer {
    at: Instant,
    remaining: f64,
    speed: f64,
    ahead: bool,
}

impl PlaybackBuffer {
    pub(crate) fn update(previous: Option<Self>, seconds: f64, speed: f64) -> Result<Self> {
        ensure!(
            seconds.is_finite() && seconds >= 0.0 && (speed == 0.0 || (0.5..=3.0).contains(&speed)),
            "播放缓冲或倍速无效。"
        );
        let remaining = if speed == 0.0 { 0.0 } else { seconds / speed };
        let now = Instant::now();
        let ahead = speed > 0.0
            && (remaining <= 8.0
                || remaining < 12.0
                    && previous
                        .filter(|sample| sample.fresh(now))
                        .is_none_or(|sample| sample.ahead));
        Ok(Self {
            at: now,
            remaining,
            speed,
            ahead,
        })
    }

    fn fresh(self, now: Instant) -> bool {
        now.saturating_duration_since(self.at) < Duration::from_secs(3)
    }

    pub(crate) fn prefetch(self) -> bool {
        self.ahead && self.fresh(Instant::now())
    }
}

#[derive(Clone, Copy)]
pub(crate) struct Fetch {
    usage: Use,
    buffer: Option<PlaybackBuffer>,
}

impl From<Use> for Fetch {
    fn from(usage: Use) -> Self {
        Self {
            usage,
            buffer: None,
        }
    }
}

impl Fetch {
    pub(crate) fn segment(buffer: Option<PlaybackBuffer>) -> Self {
        Self {
            usage: Use::Segment,
            buffer,
        }
    }
}

struct SegmentSample {
    direct: bool,
    speed: f64,
    bitrate: f64,
    seconds: f64,
    streak: u32,
    dropped: bool,
}

// Keep media samples separate from manifest latency. A network change replaces
// the route, so a late body can only update its old sample set.
#[derive(Default)]
struct SegmentRates {
    rates: [Option<(Instant, f64)>; 2],
    preferred: Option<bool>,
    latest: Option<SegmentSample>,
}

impl SegmentRates {
    fn record(&mut self, direct: bool, bytes: u64, seconds: f64, elapsed: Duration, now: Instant) {
        let index = usize::from(direct);
        let speed = bytes as f64 / elapsed.as_secs_f64();
        let needed = bytes as f64 / seconds;
        let previous =
            self.rates[index].filter(|(at, _)| now.duration_since(*at) < Duration::from_secs(300));
        let streak = self
            .latest
            .as_ref()
            .filter(|last| previous.is_some() && last.direct == direct)
            .map_or(1, |last| last.streak.saturating_add(1));
        self.latest = Some(SegmentSample {
            direct,
            speed,
            bitrate: needed,
            seconds,
            streak,
            dropped: previous.is_some_and(|(_, last)| speed < last * 0.55),
        });
        // React to a missed playback deadline immediately. Smooth faster
        // transfers so small swings on a variable-bitrate stream don't flap.
        let estimate = match previous {
            Some((_, last)) if speed >= needed => (last + speed) / 2.0,
            _ => speed,
        };
        self.rates[index] = Some((now, estimate));
        let Some((_, other)) = self.rates[1 - index] else { return };
        let current = self.preferred.unwrap_or(!direct);
        let (active, alternate) = if current == direct { (estimate, other) } else { (other, estimate) };
        let switch = alternate > active * 1.2 || (active < needed && alternate >= needed);
        self.preferred = Some(if switch { !current } else { current });
    }

    fn choose(&self, now: Instant, buffer: Option<PlaybackBuffer>) -> Option<bool> {
        let fresh = self.rates.map(|rate| {
            rate.is_some_and(|(at, _)| now.saturating_duration_since(at) < Duration::from_secs(300))
        });
        match fresh {
            [false, false] => None,
            // Sample the other route with the next real segment, never a
            // second download of the same one.
            [true, false] => Some(true),
            [false, true] => Some(false),
            [true, true] => {
                let Some(buffer) = buffer.filter(|sample| sample.speed > 0.0 && sample.fresh(now))
                else {
                    return self.preferred;
                };
                let current = self.latest.as_ref().unwrap();
                let (at, alternate) = self.rates[usize::from(!current.direct)].unwrap();
                let need = current.bitrate * buffer.speed;
                let part = current.seconds / buffer.speed;
                let reserve = (buffer.remaining
                    - now.saturating_duration_since(buffer.at).as_secs_f64())
                .max(0.0);
                let critical = reserve <= (part * 1.25).max(4.0);
                let risk = reserve < (part * 3.0).max(12.0) && current.speed < need * 1.15;
                // Hold through small fluctuations. A missed deadline can break
                // the two-segment dwell when another path can sustain playback.
                let catches_up =
                    current.speed < need && alternate >= need && alternate > current.speed * 1.1;
                let switch = risk
                    && (current.streak >= 2 || current.dropped || critical && catches_up)
                    && (alternate > current.speed * 1.25 || catches_up);
                // A previously slow path may have recovered. Only spend a real
                // segment on it if consumption is outrunning both known rates.
                let revisit = risk
                    && current.speed < need
                    && current.streak >= 3
                    && now.saturating_duration_since(at) >= Duration::from_secs(20);
                Some(if switch || revisit {
                    !current.direct
                } else {
                    current.direct
                })
            }
        }
    }
}

pub(crate) struct SegmentTransfer {
    rates: Arc<Mutex<SegmentRates>>,
    direct: bool,
    elapsed: Duration,
}

impl Route {
    fn preferred(&self) -> bool {
        if self.system.failed.is_some() {
            return self.direct.failed.is_none();
        }
        if self.direct.failed.is_some() {
            return false;
        }
        matches!((self.system.measured, self.direct.measured),
            (Some((_, system)), Some((_, direct))) if direct + Duration::from_millis(20) < system)
    }

    fn record(
        &mut self,
        direct: bool,
        started: Instant,
        result: &std::result::Result<reqwest::Response, reqwest::Error>,
    ) {
        let sample = if direct {
            &mut self.direct
        } else {
            &mut self.system
        };
        let now = Instant::now();
        match result {
            Ok(response) if response.status().is_success() => {
                let elapsed = now - started;
                sample.measured = Some((
                    now,
                    sample
                        .measured
                        .map_or(elapsed, |(_, last)| (last + elapsed) / 2),
                ));
                sample.failed = None;
            }
            Err(error)
                if caused_by_fake_ip(error)
                    || connection_unavailable(error)
                    || error.is_timeout() =>
            {
                sample.failed = Some(now)
            }
            _ => self.retry = Some(now + Duration::from_secs(60)),
        }
    }
}

struct RouteTrial<'a> {
    routes: &'a Mutex<HashMap<String, Route>>,
    generation: &'a AtomicU64,
    epoch: u64,
    host: &'a str,
    direct: bool,
    started: Instant,
}

impl RouteTrial<'_> {
    fn record(&self, result: &std::result::Result<reqwest::Response, reqwest::Error>) {
        let mut routes = self.routes.lock().unwrap();
        if self.generation.load(Ordering::Acquire) == self.epoch
            && let Some(route) = routes.get_mut(self.host)
        {
            route.record(self.direct, self.started, result);
        }
    }
}

impl Drop for RouteTrial<'_> {
    fn drop(&mut self) {
        if let Some(route) = self.routes.lock().unwrap().get_mut(self.host) {
            route.sampling = false;
        }
    }
}

#[cfg(any(target_vendor = "apple", target_os = "android"))]
pub(crate) fn environment_proxy() -> bool {
    cfg!(target_os = "macos") && [
        "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"
    ].iter().any(|name| std::env::var_os(name).is_some_and(|value| !value.is_empty()))
}

struct NetworkClients {
    direct: Client,
    #[cfg(windows)]
    system: Arc<OnceLock<crate::pac::SystemProxy>>,
    #[cfg(not(windows))]
    system: Arc<OnceLock<Matcher>>,
    proxies: HashMap<Uri, Client>,
}

impl NetworkClients {
    fn new(mobile: bool) -> Result<Self> {
        Ok(Self {
            direct: guarded_client(mobile, false)?,
            system: Arc::new(OnceLock::new()),
            proxies: Default::default(),
        })
    }
}

pub struct Origin {
    mobile: bool,
    clients: Mutex<NetworkClients>,
    generation: AtomicU64,
    routes: Mutex<HashMap<String, Route>>,
    #[cfg(test)]
    test_choices: Option<Vec<Option<Uri>>>,
    #[cfg(test)]
    test_answers: Option<Vec<SocketAddr>>,
    #[cfg(feature = "fixture")]
    pub fixture: Option<crate::fixture::Fixture>,
    #[cfg(feature = "fixture")]
    pub fixture_range: Option<crate::fixture::RangeFixture>,
}

impl Origin {
    pub fn new(settings: &Settings) -> Result<Self> {
        #[cfg(not(feature = "fixture"))]
        let _ = settings;
        #[allow(unused_mut)]
        let mut origin = Self::network_only()?;
        #[cfg(feature = "fixture")]
        {
            origin.fixture = settings
                .fixture
                .as_deref()
                .map(|path| {
                    crate::fixture::Fixture::new(
                        path,
                        settings.fixture_delay,
                        settings.fixture_stall,
                        settings.fixture_trace,
                    )
                })
                .transpose()?;
            origin.fixture_range = settings.fixture_range.clone();
        }
        Ok(origin)
    }

    fn network_only() -> Result<Self> {
        Self::with_platform(false)
    }

    pub(crate) fn with_platform(mobile: bool) -> Result<Self> {
        Ok(Self {
            mobile,
            clients: Mutex::new(NetworkClients::new(mobile)?),
            generation: AtomicU64::new(0),
            routes: Default::default(),
            #[cfg(test)]
            test_choices: None,
            #[cfg(test)]
            test_answers: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
        })
    }

    pub fn network_changed(&self) -> Result<()> {
        let fresh = NetworkClients::new(self.mobile)?;
        // Keep active samples as placeholders until their guards drop.
        let mut routes = self.routes.lock().unwrap();
        let mut clients = self.clients.lock().unwrap();
        *clients = fresh;
        self.generation.fetch_add(1, Ordering::AcqRel);
        routes.retain(|_, route| {
            if route.sampling {
                *route = Route { sampling: true, ..Route::default() };
                true
            } else {
                false
            }
        });
        Ok(())
    }

    fn client() -> reqwest::ClientBuilder {
        Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .user_agent("Togata/3 (https://github.com/M1gr4ine/Togata)")
            .connect_timeout(Duration::from_secs(6))
            .read_timeout(Duration::from_secs(20))
            .http2_initial_stream_window_size(4 * 1024 * 1024)
            .pool_idle_timeout(Duration::from_secs(240))
            .pool_max_idle_per_host(4)
    }

    fn route<'a>(
        &'a self,
        host: &'a str,
        segment: bool,
        buffer: Option<PlaybackBuffer>,
    ) -> (bool, Option<RouteTrial<'a>>) {
        let mut routes = self.routes.lock().unwrap();
        if routes.len() >= 256 && !routes.contains_key(host) {
            if let Some(stale) = routes
                .iter()
                .find(|(_, route)| !route.sampling)
                .map(|(host, _)| host.clone())
            {
                routes.remove(&stale);
            } else {
                return (false, None);
            }
        }
        let route = routes.entry(host.to_owned()).or_default();
        let now = Instant::now();
        let preferred = || {
            if segment && route.system.failed.is_none() && route.direct.failed.is_none()
                && let Some(direct) = route.segments.lock().unwrap().choose(now, buffer)
            {
                return direct;
            }
            route.preferred()
        };
        if route.retry.is_some_and(|retry| retry > now) {
            return (route.preferred(), None);
        }
        if route.sampling {
            return (preferred(), None);
        }
        let direct = if route.system.due(now) {
            false
        } else if route.direct.due(now) {
            true
        } else {
            return (preferred(), None);
        };
        route.sampling = true;
        (
            direct,
            Some(RouteTrial {
                routes: &self.routes,
                generation: &self.generation,
                epoch: self.generation.load(Ordering::Acquire),
                host,
                direct,
                started: now,
            }),
        )
    }

    async fn system_choices(&self, uri: &Uri) -> Result<Vec<Option<Uri>>> {
        #[cfg(test)]
        if let Some(choices) = &self.test_choices {
            return Ok(choices.clone());
        }
        let system = self.clients.lock().unwrap().system.clone();
        #[cfg(windows)]
        {
            system.get_or_init(crate::pac::SystemProxy::new).choices(uri).await
        }
        #[cfg(not(windows))]
        {
            #[cfg(any(target_vendor = "apple", target_os = "android"))]
            {
                // Use only explicit environment settings on macOS. Query the
                // native service for each destination so bypass rules survive.
                if !environment_proxy() {
                    let scheme = uri.scheme_str().context("缺少媒体协议。")?;
                    let authority = uri.authority().context("缺少媒体主机。")?;
                    let origin = format!("{scheme}://{authority}");
                    return tokio::task::spawn_blocking(move || {
                        crate::mobile::proxy_choice(&origin).map(|choice| vec![choice])
                    }).await.context("系统代理查询失败。")?;
                }
            }
            Ok(vec![system.get_or_init(Matcher::from_env)
                .intercept(uri).map(|proxy| proxy.uri().clone())])
        }
    }

    async fn validate_proxy(&self, host: &str, proxy: &Uri, usage: Use) -> Result<()> {
        #[cfg(test)]
        if let Some(addresses) = &self.test_answers {
            return approve_proxy(host, proxy, addresses, usage);
        }
        approve_proxy(host, proxy, &lookup(host).await?, usage)
    }

    fn record_route(
        &self,
        epoch: u64,
        host: &str,
        direct: bool,
        started: Instant,
        result: &std::result::Result<reqwest::Response, reqwest::Error>,
    ) {
        let mut routes = self.routes.lock().unwrap();
        if self.generation.load(Ordering::Acquire) == epoch
            && let Some(route) = routes.get_mut(host)
        {
            route.record(direct, started, result);
        }
    }

    fn fail_system_route(&self, epoch: u64, host: &str) {
        let mut routes = self.routes.lock().unwrap();
        if self.generation.load(Ordering::Acquire) == epoch
            && let Some(route) = routes.get_mut(host)
        {
            route.system.failed = Some(Instant::now());
        }
    }

    async fn send(
        &self,
        url: &Url,
        mode: Mode,
        range: Option<(u64, Option<u64>)>,
        validator: Option<&str>,
        request: impl Into<Fetch>,
    ) -> Result<Incoming> {
        let request = request.into();
        #[cfg(feature = "fixture")]
        let mode = if self
            .fixture_range
            .as_ref()
            .is_some_and(|test| test.url == *url)
        {
            ensure!(
                request.usage == Use::File && range.is_some(),
                "离线范围源只接受 MP4 Range 请求。"
            );
            Mode::Direct
        } else {
            if let Some(fixture) = &self.fixture {
                return fixture.get(url, range, validator).await;
            }
            ensure!(
                self.fixture_range.is_none(),
                "离线模式不允许访问已登记范围源以外的地址。"
            );
            mode
        };
        let range = range.map(|(from, to)| {
            let to = to.map_or_else(String::new, |to| to.to_string());
            format!("bytes={from}-{to}")
        });
        self.send_request(url, mode, Method::GET, range.as_deref(), validator, request)
            .await
    }

    pub(crate) async fn send_request(
        &self,
        url: &Url,
        mode: Mode,
        method: Method,
        range: Option<&str>,
        validator: Option<&str>,
        request: impl Into<Fetch>,
    ) -> Result<Incoming> {
        let Fetch {
            usage: use_case,
            buffer,
        } = request.into();
        if self.mobile {
            ensure!(matches!(method, Method::GET | Method::HEAD), "手机媒体请求方式无效。");
            resolve_mobile(url.as_str(), None)?;
        }
        let host = url.host_str().context("播放源没有域名。")?;
        let uri: Uri = url
            .as_str()
            .parse()
            .map_err(|_| anyhow!("播放源地址不受支持。"))?;
        let epoch = self.generation.load(Ordering::Acquire);
        let segment = use_case == Use::Segment && method == Method::GET
            && matches!(range, None | Some("bytes=0-"));
        let (direct, trial) = match mode {
            Mode::System | Mode::Proxy | Mode::Fixed { .. } => (false, None),
            Mode::Auto => self.route(host, segment, buffer),
            Mode::Direct => (true, None),
        };
        let picks = if direct {
            vec![None]
        } else if let Mode::Fixed {
            proxy,
            check_system,
        } = mode
        {
            let fixed: Uri = format!("http://{proxy}").parse()?;
            if check_system {
                let blocked = PolicyBlocked("固定代理与域名要求的系统线路不一致，已停止媒体请求。");
                let choices = self.system_choices(&uri).await.map_err(|_| blocked)?;
                ensure!(
                    choices.first().and_then(Option::as_ref) == Some(&fixed),
                    blocked
                );
            }
            // Keep only this endpoint. A later DIRECT or alternate proxy in
            // the system list would violate the selected exit.
            vec![Some(fixed)]
        } else if mode == Mode::Proxy {
            let blocked = PolicyBlocked("没有可用的系统代理，已停止媒体请求。");
            let choices = self.system_choices(&uri).await.map_err(|_| blocked)?;
            let proxies: Vec<_> = choices
                .into_iter()
                .take_while(|choice| {
                    matches!(
                        choice.as_ref().and_then(Uri::scheme_str),
                        Some("http" | "https")
                    )
                })
                .collect();
            ensure!(!proxies.is_empty(), blocked);
            proxies
        } else {
            self.system_choices(&uri).await?
        };
        let mut attempt = picks.into_iter().peekable();
        let direct_started = Instant::now();
        let mut direct_recorded = false;
        let mut fallback_started = None;
        let mut first_fallback_validated = false;
        let received = loop {
            let proxy = attempt.next().context("系统没有返回可用的播放线路。")?;
            if let Some(proxy) = proxy.as_ref() {
                if first_fallback_validated {
                    first_fallback_validated = false;
                } else {
                    let validation = tokio::time::timeout(
                        Duration::from_secs(6),
                        self.validate_proxy(host, proxy, use_case),
                    )
                    .await
                    .context("播放源域名解析超时。")
                    .and_then(|result| result);
                    if let Err(error) = validation {
                        if fallback_started.is_some() {
                            self.fail_system_route(epoch, host);
                        }
                        return Err(error);
                    }
                }
            }
            let use_tunnel = desktop_tunnel_allowed(
                mode,
                url,
                use_case,
                proxy.is_some(),
                attempt.clone().any(|next| next.is_some()),
            );
            let client = self.proxy_client(proxy.as_ref(), host)?;
            let make_request = |client: &Client| {
                let mut request = client
                    .request(method.clone(), url.clone())
                    .header(header::ACCEPT_ENCODING, "identity");
                if let Some(range) = range {
                    request = request.header(header::RANGE, range);
                }
                if let Some(value) = validator {
                    request = request.header(header::IF_RANGE, value);
                }
                request
            };
            let mut response = make_request(&client).send().await;
            // Only a DNS rejection can be retried. A fresh client prevents
            // reusing a connection after the verified tunnel has changed.
            if use_tunnel && response.as_ref().is_err_and(|error| caused_by_fake_ip(error)) {
                // Auto can initially select direct without consulting the
                // system; preserve its configured proxy priority.
                let no_proxy = if mode == Mode::Auto && direct {
                    matches!(
                        tokio::time::timeout(Duration::from_secs(6), self.system_choices(&uri)).await,
                        Ok(Ok(choices)) if !choices.is_empty() && choices.iter().all(Option::is_none)
                    )
                } else {
                    true
                };
                if no_proxy {
                    let tunnel = Self::client()
                        .pool_max_idle_per_host(0)
                        .dns_resolver(Arc::new(GuardedDns {
                            tunnel: true,
                            ..GuardedDns::default()
                        }))
                        .build()
                        .context("无法初始化隧道线路。")?;
                    response = make_request(&tunnel).send().await;
                }
            }
            // A rejected Fake-IP answer or a confirmed TCP connect failure
            // happens before TLS and before an HTTP request is sent.
            // Retry only through an approved configured proxy.
            if mode == Mode::Auto
                && direct
                && proxy.is_none()
                && fallback_started.is_none()
                && response
                    .as_ref()
                    .is_err_and(|error| caused_by_fake_ip(error) || tcp_connect_failed(error))
            {
                self.record_route(epoch, host, true, direct_started, &response);
                direct_recorded = true;
                let started = Instant::now();
                if let Ok(picks) = self.system_choices(&uri).await
                    && let Some(Some(first)) = picks.first()
                    && matches!(
                        tokio::time::timeout(
                            Duration::from_secs(6),
                            self.validate_proxy(host, first, use_case)
                        )
                        .await,
                        Ok(Ok(()))
                    )
                {
                    // Do not go back to DIRECT after the rejected DNS answer.
                    let proxies: Vec<_> = picks.into_iter().take_while(Option::is_some).collect();
                    attempt = proxies.into_iter().peekable();
                    fallback_started = Some(started);
                    first_fallback_validated = true;
                    continue;
                }
            }
            // A reset during TLS or an HTTP error is not evidence that
            // replaying the request on another system route is safe.
            if attempt.peek().is_none() || !response.as_ref().is_err_and(tcp_connect_failed) {
                break response;
            }
        };
        if let Some(started) = fallback_started {
            self.record_route(epoch, host, false, started, &received);
        } else if !direct_recorded {
            if let Some(trial) = trial.as_ref() {
                trial.record(&received);
            } else if mode == Mode::Auto
                && received.as_ref().is_err_and(|error| {
                    caused_by_fake_ip(error) || connection_unavailable(error) || error.is_timeout()
                })
            {
                // A preferred route can fail between scheduled samples. Give
                // it the same cooldown as a failed sampling request.
                self.record_route(epoch, host, direct, direct_started, &received);
            }
        }
        let response = received.map_err(|error| {
            if caused_by_fake_ip(&error) {
                anyhow!(FakeIpError)
            } else if let Some(block) = network_cause::<PolicyBlocked>(&error) {
                anyhow!(*block)
            } else if matches!(mode, Mode::Fixed { .. }) && error.is_connect() {
                anyhow!(PolicyBlocked("无法通过固定代理连接播放源，已停止请求。"))
            } else if error.is_timeout() {
                anyhow!("播放源请求超时。")
            } else if error.is_connect() {
                anyhow!("无法连接播放源，请检查网络或线路设置。")
            } else {
                anyhow!("播放源 HTTP 请求失败。")
            }
        })?;
        let mut incoming = Incoming::from(response);
        if mode == Mode::Auto && segment && incoming.status.is_success() {
            let routes = self.routes.lock().unwrap();
            if self.generation.load(Ordering::Acquire) == epoch && let Some(route) = routes.get(host) {
                incoming.transfer = Some(SegmentTransfer {
                    rates: route.segments.clone(),
                    direct: direct && fallback_started.is_none(),
                    elapsed: fallback_started.unwrap_or(direct_started).elapsed(),
                });
            }
        }
        Ok(incoming)
    }

    fn proxy_client(&self, proxy: Option<&Uri>, origin_host: &str) -> Result<Client> {
        if let Some(proxy) = proxy {
            let proxy_host = proxy.host().context("系统代理缺少主机名。")?;
            ensure!(
                !proxy_host
                    .trim_end_matches('.')
                    .eq_ignore_ascii_case(origin_host.trim_end_matches('.')),
                PolicyBlocked("片源域名不能与系统代理目标相同。")
            );
            let mut clients = self.clients.lock().unwrap();
            if let Some(client) = clients.proxies.get(proxy) {
                Ok(client.clone())
            } else {
                ensure!(
                    matches!(
                        proxy.scheme_str(),
                        Some("http" | "https" | "socks4" | "socks4a" | "socks5" | "socks5h")
                    ) && proxy
                        .authority()
                        .is_some_and(|authority| !authority.as_str().contains('@')),
                    PolicyBlocked("系统代理协议不支持，或地址包含账号口令。")
                );
                let config = Proxy::all(proxy.to_string()).context("系统代理地址无效。")?;
                let client = Self::client()
                    .proxy(config)
                    .dns_resolver(Arc::new(GuardedDns {
                        trusted_proxy_host: Some(proxy_host.to_owned()),
                        ..GuardedDns::default()
                    }))
                    .build()
                    .context("无法初始化系统代理。")?;
                clients.proxies.insert(proxy.clone(), client.clone());
                Ok(client)
            }
        } else {
            Ok(self.clients.lock().unwrap().direct.clone())
        }
    }

    pub async fn get(
        &self,
        url: &Url,
        plan: impl Into<Plan>,
        range: Option<(u64, Option<u64>)>,
        validator: Option<&str>,
        request: impl Into<Fetch>,
    ) -> Result<Incoming> {
        let request = request.into();
        let use_case = request.usage;
        let plan = plan.into();
        let mut mode = plan.mode;
        let mut current = url.clone();
        for hop in 0..=3 {
            mode = plan.restrict(&current, mode)?;
            let response = match self.send(&current, mode, range, validator, request).await {
                Err(error) if error.is::<FakeIpError>() => {
                    let stage = match use_case {
                        Use::Text => "清单或字幕",
                        Use::Segment => "视频分片",
                        Use::File | Use::Probe => "视频文件",
                    };
                    let advice = if mode == Mode::Direct {
                        "请将对应线路改为跟随系统，或为该域名启用真实 DNS 解析。"
                    } else {
                        "请检查本机代理，或为该域名启用真实 DNS 解析。"
                    };
                    // Never put a signed playlist URL, path or query in the error.
                    let host = current.host_str().unwrap_or_default();
                    return Err(error.context(format!("{stage}域名 {host} 返回 Fake-IP。{advice}")));
                }
                result => result?,
            };
            if matches!(response.status.as_u16(), 301 | 302 | 303 | 307 | 308)
                && use_case != Use::File
            {
                ensure!(hop < 3, "播放源重定向超过 3 次。");
                current = resolve(
                    response
                        .header(header::LOCATION)
                        .context("播放源缺少重定向目标。")?,
                    Some(&current),
                )?;
                continue;
            }
            if use_case == Use::File {
                return Ok(response);
            }
            let status = response.status;
            ensure!(
                status == StatusCode::OK
                    || status == StatusCode::PARTIAL_CONTENT
                        && matches!(use_case, Use::Segment | Use::Probe),
                "播放源返回 HTTP {status}，无法读取媒体。"
            );
            ensure!(
                !matches!(
                    response.mime().as_str(),
                    "text/html" | "application/xhtml+xml" | "application/json"
                ),
                "播放源返回网页而不是媒体。"
            );
            ensure!(response.identity(), "播放源返回了不支持的内容编码。");
            return Ok(response);
        }
        unreachable!("redirect limit is enforced above")
    }

    pub async fn text(&self, url: &Url, mode: &Plan, limit: usize) -> Result<(Url, String, usize)> {
        let mut response = self.get(url, mode.clone(), None, None, Use::Text).await?;
        let data = response.read(limit, false).await?;
        let text = std::str::from_utf8(&data).context("播放清单或字幕不是 UTF-8。")?;
        Ok((
            response.url,
            text.strip_prefix('\u{feff}').unwrap_or(text).to_owned(),
            data.len(),
        ))
    }
}

fn caused_by_fake_ip(error: &(dyn std::error::Error + 'static)) -> bool {
    network_cause::<FakeIpError>(error).is_some()
}

fn network_cause<'a, T: std::error::Error + 'static>(
    error: &'a (dyn std::error::Error + 'static),
) -> Option<&'a T> {
    let mut cause = Some(error);
    while let Some(current) = cause {
        if let Some(typed) = current.downcast_ref::<T>() {
            return Some(typed);
        }
        cause = current.source();
    }
    None
}

// Hyper's pinned HttpConnector wraps errors from the TCP connect operation
// in a distinct source with this message.  Check that wrapper as well as the
// underlying OS error, so a reset during TLS cannot trigger an HTTP retry.
// If the dependency changes its error shape, this safely stops retrying.
fn tcp_connect_failed(error: &reqwest::Error) -> bool {
    if !connection_unavailable(error) {
        return false;
    }
    let mut source = std::error::Error::source(error);
    while let Some(cause) = source {
        if cause.to_string() == "tcp connect error"
            && cause
                .source()
                .is_some_and(|inner| inner.downcast_ref::<std::io::Error>().is_some())
        {
            return true;
        }
        source = cause.source();
    }
    false
}

fn connection_unavailable(error: &reqwest::Error) -> bool {
    use std::error::Error;
    use std::io::{Error as IoError, ErrorKind::*};
    if !error.is_connect() {
        return false;
    }
    let mut source = error.source();
    while let Some(cause) = source {
        if let Some(io) = cause.downcast_ref::<IoError>()
            && matches!(
                io.kind(),
                ConnectionRefused
                    | ConnectionAborted
                    | ConnectionReset
                    | HostUnreachable
                    | NetworkUnreachable
                    | NotConnected
                    | AddrNotAvailable
                    | NotFound
                    | TimedOut
            )
        {
            return true;
        }
        source = cause.source();
    }
    false
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Use {
    Text,
    Segment,
    File,
    Probe,
}

pub struct Incoming {
    pub url: Url,
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Body,
    pub(crate) transfer: Option<SegmentTransfer>,
}

pub enum Body {
    Http(reqwest::Response),
    #[cfg(feature = "fixture")]
    Fixture(crate::fixture::FixtureBody),
}

impl From<reqwest::Response> for Incoming {
    fn from(response: reqwest::Response) -> Self {
        Self {
            url: response.url().clone(),
            status: response.status(),
            headers: response.headers().clone(),
            body: Body::Http(response),
            transfer: None,
        }
    }
}

impl Incoming {
    pub fn header(&self, name: header::HeaderName) -> Option<&str> {
        let all = self.headers.get_all(name);
        let mut values = all.iter();
        let value = values.next()?.to_str().ok()?;
        values.next().is_none().then_some(value)
    }

    pub fn mime(&self) -> String {
        self.header(header::CONTENT_TYPE)
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase()
    }

    pub fn identity(&self) -> bool {
        self.headers
            .get_all(header::CONTENT_ENCODING)
            .iter()
            .all(|value| value.as_bytes().eq_ignore_ascii_case(b"identity"))
    }

    pub fn length(&self) -> Option<u64> {
        self.header(header::CONTENT_LENGTH)?.parse().ok()
    }

    pub fn etag(&self) -> Option<String> {
        let value = self.header(header::ETAG)?;
        if value.len() == 32
            && self.url.host_str() == Some("upload.wikimedia.org")
            && value.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Some(format!("\"{value}\""));
        }
        let tag = value.strip_prefix('"')?.strip_suffix('"')?;
        (!tag.is_empty() && tag.bytes().all(|b| b == 0x21 || (0x23..=0x7e).contains(&b)))
            .then(|| value.to_owned())
    }

    pub fn content_range(&self) -> Option<ByteRange> {
        let (bounds, total) = self
            .header(header::CONTENT_RANGE)?
            .strip_prefix("bytes ")?
            .split_once('/')?;
        let (from, to) = bounds.split_once('-')?;
        let range = ByteRange {
            from: from.parse().ok()?,
            to: to.parse().ok()?,
            total: total.parse().ok()?,
        };
        (range.from <= range.to && range.to < range.total).then_some(range)
    }

    pub async fn next(&mut self) -> Result<Option<Bytes>> {
        // Count only upstream waits. A paused decoder can block loopback
        // writes for seconds without the network getting any slower.
        let start = self.transfer.as_ref().map(|_| Instant::now());
        let result = match &mut self.body {
            Body::Http(body) => body
                .chunk()
                .await
                .map_err(|_| anyhow!("播放源响应提前结束或读取超时。")),
            #[cfg(feature = "fixture")]
            Body::Fixture(body) => body.next().await,
        };
        if let (Some(transfer), Some(start)) = (&mut self.transfer, start) {
            transfer.elapsed += start.elapsed();
        }
        result
    }

    pub(crate) fn finish_segment(&self, seconds: f64, bytes: u64) {
        if let Some(transfer) = &self.transfer
            && seconds > 0.0 && seconds.is_finite() && bytes > 0 && !transfer.elapsed.is_zero()
        {
            transfer.rates.lock().unwrap().record(
                transfer.direct,
                bytes,
                seconds,
                transfer.elapsed,
                Instant::now(),
            );
        }
    }

    pub async fn read(&mut self, limit: usize, prefix: bool) -> Result<Bytes> {
        let declared = self.length();
        if !prefix {
            ensure!(
                declared.is_none_or(|length| length <= limit as u64),
                "播放源返回的数据超过限额。"
            );
        }
        let mut data = BytesMut::with_capacity(
            declared.map_or(limit.min(16384), |length| length.min(limit as u64) as usize),
        );
        while let Some(chunk) = self.next().await? {
            let left = limit - data.len();
            if chunk.len() > left && !prefix {
                bail!("播放源返回的数据超过限额。");
            }
            data.extend_from_slice(&chunk[..chunk.len().min(left)]);
            if prefix && data.len() == limit {
                break;
            }
        }
        ensure!(
            declared
                .is_none_or(|length| data.len() as u64 == length || prefix && data.len() == limit),
            "播放源响应长度不符。"
        );
        Ok(data.freeze())
    }
}

#[derive(Clone, Copy)]
pub struct ByteRange {
    pub from: u64,
    pub to: u64,
    pub total: u64,
}

impl ByteRange {
    pub fn len(self) -> u64 {
        self.to - self.from + 1
    }
}

#[cfg(all(test, feature = "fixture"))]
#[path = "buffer_replay.rs"]
mod buffer_replay;

#[cfg(test)]
mod tests {
    use super::*;

    struct LoopbackDns(u16);
    impl Resolve for LoopbackDns {
        fn resolve(&self, _: Name) -> Resolving {
            let port = self.0;
            Box::pin(async move {
                Ok(Box::new(vec![SocketAddr::from(([127, 0, 0, 1], port))].into_iter()) as Addrs)
            })
        }
    }

    struct FakeDns;
    impl Resolve for FakeDns {
        fn resolve(&self, _: Name) -> Resolving {
            GuardedDns::default().resolve("198.18.0.7".parse().unwrap())
        }
    }

    #[tokio::test]
    async fn automatic_segments_use_body_speed_without_replaying_or_changing_manifest_policy() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        async fn serve(listener: tokio::net::TcpListener, proxy: bool) {
            loop {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = [0; 1024];
                let length = socket.read(&mut request).await.unwrap();
                let head = std::str::from_utf8(&request[..length]).unwrap();
                assert_eq!(head.starts_with("GET http://"), proxy);
                if !proxy {
                    tokio::time::sleep(Duration::from_millis(65)).await;
                }
                socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 65536\r\nConnection: close\r\n\r\n").await.unwrap();
                if proxy {
                    tokio::time::sleep(Duration::from_millis(400)).await;
                }
                socket.write_all(&vec![if proxy { b'P' } else { b'D' }; 65536]).await.unwrap();
            }
        }

        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let direct = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut origin = Origin::network_only().unwrap();
        origin.clients.lock().unwrap().direct = Origin::client()
            .dns_resolver(Arc::new(LoopbackDns(direct.local_addr().unwrap().port())))
            .build().unwrap();
        origin.test_answers = Some(vec!["8.8.8.8:0".parse().unwrap()]);
        origin.test_choices = Some(vec![Some(format!("http://{}", proxy.local_addr().unwrap()).parse().unwrap())]);
        let servers = [tokio::spawn(serve(proxy, true)), tokio::spawn(serve(direct, false))];
        let url = Url::parse("http://archive.org/part.ts").unwrap();
        for (mode, usage, expected) in [
            (Mode::Auto, Use::Segment, b'P'),
            (Mode::Auto, Use::Segment, b'D'),
            (Mode::Auto, Use::Segment, b'D'),
            (Mode::Auto, Use::Text, b'P'),
            (Mode::System, Use::Segment, b'P'),
            (Mode::Direct, Use::Segment, b'D'),
        ] {
            let mut response = origin.send(&url, mode, None, None, usage).await.unwrap();
            let data = response.read(65536, false).await.unwrap();
            assert_eq!(data[0], expected);
            response.finish_segment(0.25, data.len() as u64);
        }
        for server in servers {
            server.abort();
        }
    }

    #[test]
    fn segment_choice_reacts_to_starvation_without_chasing_small_speed_changes() {
        let mut rates = SegmentRates::default();
        let mut segment = |direct, millis| {
            rates.record(
                direct,
                1000000,
                1.0,
                Duration::from_millis(millis),
                Instant::now(),
            );
            rates.choose(Instant::now(), None)
        };
        assert_eq!(segment(false, 900), Some(true));
        assert_eq!(segment(true, 850), Some(false));
        assert_eq!(segment(false, 1100), Some(true));
        assert_eq!(segment(true, 2000), Some(false));
        assert_eq!(
            rates.choose(Instant::now() + Duration::from_secs(301), None),
            None
        );
    }

    #[test]
    fn buffer_uses_playback_time_and_expires_without_changing_the_fixed_policy() {
        let mut rates = SegmentRates::default();
        let now = Instant::now();
        // The direct path can sustain 1× but misses 2×. P0 favors it within
        // its 20% margin. P1 can recover before the remaining 3 s run out.
        rates.record(true, 1_000_000, 2.0, Duration::from_millis(1050), now);
        rates.record(false, 1_000_000, 2.0, Duration::from_millis(920), now);
        rates.record(true, 1_000_000, 2.0, Duration::from_millis(1050), now);
        let fast = PlaybackBuffer::update(None, 6.0, 2.0).unwrap();
        let slow = PlaybackBuffer::update(None, 6.0, 1.0).unwrap();
        let full = PlaybackBuffer::update(None, 30.0, 2.0).unwrap();
        assert_eq!(rates.choose(now, None), Some(true));
        assert_eq!(rates.choose(now, Some(fast)), Some(false));
        assert_eq!(rates.choose(now, Some(slow)), Some(true));
        assert_eq!(rates.choose(now, Some(full)), Some(true));
        assert_eq!(
            rates.choose(fast.at + Duration::from_secs(4), Some(fast)),
            Some(true)
        );
        assert!(PlaybackBuffer::update(None, -1.0, 1.0).is_err());
        assert!(PlaybackBuffer::update(None, 1.0, f64::NAN).is_err());
    }

    #[tokio::test]
    async fn network_change_replaces_pools_and_keeps_existing_responses_and_trial_safe() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let origin = Origin::network_only().unwrap();
        let proxy: Uri = "http://127.0.0.1:9876".parse().unwrap();
        let _ = origin.proxy_client(Some(&proxy), "fixture.example").unwrap();
        let old_client = origin.proxy_client(None, "fixture.example").unwrap();
        let old_system = origin.clients.lock().unwrap().system.clone();
        let (server_ready, release) = tokio::sync::oneshot::channel::<()>();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 2048];
            assert!(socket.read(&mut request).await.unwrap() > 0);
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n").await.unwrap();
            release.await.unwrap();
            socket.write_all(b"done").await.unwrap();
        });
        let response = old_client.get(format!("http://{address}/")).send().await.unwrap();
        let (_, trial) = origin.route("sample.example", false, None);
        let trial = trial.unwrap();
        origin.routes.lock().unwrap().insert("old.example".into(), Route {
            retry: Some(Instant::now()),
            ..Route::default()
        });
        origin.network_changed().unwrap();
        assert_eq!(origin.generation.load(Ordering::Acquire), 1);
        {
            let clients = origin.clients.lock().unwrap();
            assert!(!Arc::ptr_eq(&old_system, &clients.system));
            assert!(clients.proxies.is_empty());
        }
        {
            let routes = origin.routes.lock().unwrap();
            assert!(!routes.contains_key("old.example"));
            assert!(routes["sample.example"].sampling);
        }
        let result: std::result::Result<_, reqwest::Error> = Ok(response);
        trial.record(&result);
        assert!(origin.routes.lock().unwrap()["sample.example"].system.measured.is_none());
        drop(trial);
        assert!(!origin.routes.lock().unwrap()["sample.example"].sampling);
        server_ready.send(()).unwrap();
        assert_eq!(result.unwrap().bytes().await.unwrap().as_ref(), b"done");
        server.await.unwrap();
        origin.network_changed().unwrap();
        assert!(origin.routes.lock().unwrap().is_empty());
    }

    #[test]
    fn network_policy_matches_catalog_and_media_for_every_hop() {
        let samples: serde_json::Value =
            serde_json::from_str(include_str!("../../test/fixtures/network_policy.json")).unwrap();
        let base = resolve("https://video.example/playlist.m3u8", None).unwrap();
        for (kind, expected) in [("public", true), ("reserved", false)] {
            for sample in samples[kind].as_array().unwrap() {
                let ip: IpAddr = sample.as_str().unwrap().parse().unwrap();
                assert_eq!(public_address(ip), expected, "{ip}");
                let url = format!(
                    "https://{}/clip",
                    match ip {
                        IpAddr::V4(_) => ip.to_string(),
                        IpAddr::V6(_) => format!("[{ip}]"),
                    }
                );
                assert_eq!(resolve_mobile(&url, None).is_ok(), expected, "{url}");
                assert_eq!(public_answers(&[SocketAddr::new(ip, 0)]), expected);
            }
        }
        for (kind, expected) in [("allowed", true), ("blocked", false)] {
            for sample in samples[kind].as_array().unwrap() {
                let raw = sample.as_str().unwrap();
                for parent in [None, Some(&base)] {
                    assert_eq!(resolve(raw, parent).is_ok(), expected, "{raw}");
                    assert_eq!(resolve_mobile(raw, parent).is_ok(), expected, "{raw}");
                }
            }
        }
    }

    #[test]
    fn media_requires_uniform_answers_and_verifies_each_synthetic_route() {
        let source = resolve_mobile("https://cdn.example/film.mp4", None).unwrap();
        assert!(resolve_mobile("//test.onion/part.ts", Some(&source)).is_err());
        let fake: SocketAddr = "198.18.1.3:0".parse().unwrap();
        let fake_other: SocketAddr = "198.19.1.3:0".parse().unwrap();
        let public: SocketAddr = "8.8.8.8:0".parse().unwrap();
        let private: SocketAddr = "10.1.2.3:0".parse().unwrap();
        let vpn = |addr| addr == fake.ip();
        assert!(routed_answers(&[fake], |_| false).is_err());
        assert_eq!(routed_answers(&[fake, fake_other], vpn).unwrap(), [fake]);
        for mixed in [[fake, public], [private, public], [fake, private]] {
            assert!(
                routed_answers(&mixed, |_| panic!("mixed answers must not query a VPN")).is_err()
            );
        }
        assert!(resolve_mobile("https://198.18.1.3/video", None).is_err());
        assert!(resolve_mobile("https://8.8.8.8/video", None).is_ok());
        assert!(resolve("https://8.8.8.8/video", None).is_err());
    }

    #[test]
    fn desktop_hls_tunnel_respects_the_selected_route_and_allowed_hosts() {
        let playlist = Url::parse("https://play.modujx16.com/movie.m3u8").unwrap();
        let segment = Url::parse("https://bf.modujx16.com/part.ts").unwrap();
        let unknown = Url::parse("https://other.example/movie.m3u8").unwrap();
        let plaintext = Url::parse("http://play.modujx16.com/movie.m3u8").unwrap();
        for mode in [Mode::System, Mode::Auto] {
            assert!(desktop_tunnel_allowed(mode, &playlist, Use::Text, false, false));
            assert!(desktop_tunnel_allowed(mode, &segment, Use::Segment, false, false));
            assert!(!desktop_tunnel_allowed(mode, &playlist, Use::Text, true, false));
            assert!(!desktop_tunnel_allowed(mode, &playlist, Use::Text, false, true));
            assert!(!desktop_tunnel_allowed(mode, &segment, Use::Text, false, false));
            assert!(!desktop_tunnel_allowed(mode, &playlist, Use::File, false, false));
            assert!(!desktop_tunnel_allowed(mode, &unknown, Use::Text, false, false));
            assert!(!desktop_tunnel_allowed(mode, &plaintext, Use::Text, false, false));
        }
        assert!(!desktop_tunnel_allowed(Mode::Direct, &playlist, Use::Text, false, false));
    }

    #[test]
    fn denies_private_or_ambiguous_targets() {
        for url in [
            "https://127.0.0.1/a",
            "https://2130706433/a",
            "https://[::1]/a",
            "https://a.local/a",
            "https://a.example:8080/a",
            "https://name@a.example/a",
            "https://a.example/%0a",
            "http://a.example/a",
            "https://a.example/a#x",
            "https://a.example\\x",
        ] {
            assert!(resolve(url, None).is_err(), "{url}");
        }
        let base = resolve("https://media.example/abc/main.m3u8", None).unwrap();
        assert_eq!(
            resolve("../0.ts?k=one", Some(&base)).unwrap().as_str(),
            "https://media.example/0.ts?k=one"
        );
        assert!(resolve("//router.private.local/a", Some(&base)).is_err());
        for ip in [
            "127.0.0.1",
            "172.16.0.1",
            "10.0.0.1",
            "169.254.169.254",
            "::ffff:192.168.1.1",
            "fe80::1",
            "fc00::1",
        ] {
            assert!(!public_address(ip.parse().unwrap()), "{ip}");
        }
        assert!(public_address("8.8.8.8".parse().unwrap()));
    }

    #[test]
    fn synthetic_address_ranges_have_exact_boundaries() {
        for address in ["198.18.0.0", "198.19.255.255", "2001:2::", "2001:2:0:ffff::1"] {
            assert!(fake_ip(address.parse().unwrap()), "{address}");
        }
        for address in ["198.17.255.255", "198.20.0.0", "2001:2:1::"] {
            assert!(!fake_ip(address.parse().unwrap()), "{address}");
        }
    }

    #[test]
    fn synthetic_webseed_requires_trusted_https_and_existing_route() {
        assert!(trusted_webseed(&Url::parse("https://webtorrent.io/torrents/").unwrap()));
        for url in [
            "http://webtorrent.io/", "https://webtorrent.io:444/", "https://webtorrent.io.invalid/",
            "https://foo.webtorrent.io/", "https://x@webtorrent.io/", "https://127.0.0.1/",
            "https://webtorrent.io/#other",
        ] {
            assert!(!trusted_webseed(&Url::parse(url).unwrap()));
        }
        let proxy: Uri = "http://127.0.0.1:8080".parse().unwrap();
        let untrusted: Uri = "http://192.168.1.1:8080".parse().unwrap();
        let fake: [SocketAddr; 2] = ["198.18.0.1:0".parse().unwrap(), "[2001:2::1]:0".parse().unwrap()];
        let public = ["1.1.1.1:0".parse().unwrap()];
        assert!(matches!(checked_webseed_route(&public, None, |_| false), Some(WebSeedRoute::Direct)));
        assert!(matches!(checked_webseed_route(&public, Some(&proxy), |_| false),
            Some(WebSeedRoute::SystemProxy(_))));
        assert!(checked_webseed_route(&public, Some(&untrusted), |_| true).is_none());
        assert!(!public_webseed_answers(&[]));
        assert!(checked_webseed_route(&[], Some(&proxy), |_| true).is_none());
        assert!(matches!(checked_webseed_route(&fake, Some(&proxy), |_| false),
            Some(WebSeedRoute::SystemProxy(_))));
        let clash: Uri = "http://127.37.9.42:8080".parse().unwrap();
        for answers in [&fake[..], &public[..]] {
            assert!(matches!(checked_webseed_route(answers, Some(&clash), |_| false),
                Some(WebSeedRoute::SystemProxy(url)) if url == clash.to_string()));
        }
        assert!(checked_webseed_route(&fake, Some(&untrusted), |_| true).is_none());
        assert!(checked_webseed_route(&fake, None, |_| false).is_none());
        assert!(matches!(checked_webseed_route(&fake, None, |ip| ip.is_ipv6()),
            Some(WebSeedRoute::Tunnel(addrs)) if addrs == [fake[1]]));
        for other in ["127.0.0.1:0", "192.168.1.1:0", "1.1.1.1:0", "[::1]:0"] {
            let mixed = [fake[0], other.parse().unwrap()];
            assert!(checked_webseed_route(&mixed, Some(&clash), |_| true).is_none());
            assert!(checked_webseed_route(&mixed, None, |_| true).is_none());
        }
    }

    #[test]
    fn fake_ip_exception_requires_exact_bundled_host_and_loopback_http_proxy() {
        fn answers(values: &[&str]) -> Vec<SocketAddr> {
            values
                .iter()
                .map(|value| format!("{value}:0").parse().unwrap())
                .collect()
        }
        let fake = answers(&["198.18.0.1", "198.19.255.254", "[2001:2::33]"]);
        let proxy: Uri = "http://127.0.0.1:8080".parse().unwrap();
        for host in [
            "assets.science.nasa.gov",
            "images-assets.nasa.gov",
            "upload.wikimedia.org",
            "archive.org",
            "video.blender.org",
        ] {
            assert!(
                approve_proxy(host, &proxy, &fake, Use::Probe).is_ok(),
                "{host}"
            );
        }
        let ipv6: Uri = "https://[::1]:8080".parse().unwrap();
        assert!(approve_proxy("archive.org", &ipv6, &fake, Use::Probe).is_ok());
        for host in [
            "example.org",
            "sub.archive.org",
            "archive.org.example",
            "ARCHIVE.ORG",
            "127.0.0.1",
        ] {
            assert!(
                approve_proxy(host, &proxy, &fake, Use::Probe).is_err(),
                "{host}"
            );
        }
        for proxy in [
            "http://127.0.0.2:8080",
            "http://192.168.1.1:8080",
            "http://localhost:8080",
            "socks5h://127.0.0.1:8080",
            "http://user@127.0.0.1:8080",
        ] {
            assert!(
                approve_proxy("archive.org", &proxy.parse().unwrap(), &fake, Use::Probe).is_err(),
                "{proxy}"
            );
        }
        for mixed in [
            vec!["198.18.0.1", "10.1.2.3"],
            vec!["198.19.0.1", "127.0.0.1"],
            vec!["198.18.0.1", "[2001:2:1::1]"],
            vec!["198.18.0.1", "10.1.2.3", "8.8.8.8"],
        ] {
            assert!(approve_proxy("archive.org", &proxy, &answers(&mixed), Use::Probe).is_err());
        }
        assert!(approve_proxy("archive.org", &proxy, &[], Use::Probe).is_err());
        // Direct connections never use the exception.
        assert!(
            routed_answers(&fake, |_| false)
                .unwrap_err()
                .downcast_ref::<FakeIpError>()
                .is_some()
        );
        assert!(routed_answers(&answers(&["8.8.8.8"]), |_| false).is_ok());
        // Every redirect target goes through resolve and its own proxy check.
        let base = resolve("https://archive.org/start", None).unwrap();
        let other = resolve("https://other.example/video", Some(&base)).unwrap();
        assert!(approve_proxy(other.host_str().unwrap(), &proxy, &fake, Use::Probe).is_err());
        assert!(resolve("https://127.0.0.1/video", Some(&base)).is_err());
    }

    #[test]
    fn tracker_proxy_exception_only_accepts_fixed_endpoints_and_pure_fake_ip() {
        let fake: Vec<SocketAddr> = ["198.18.2.1:0", "[2001:2::1]:0"]
            .iter().map(|value| value.parse().unwrap()).collect();
        let loopback: Uri = "http://127.0.0.1:8080".parse().unwrap();
        for endpoint in crate::mobile::HTTPS_TRACKERS {
            let url = Url::parse(&format!("{endpoint}?info_hash=fixture")).unwrap();
            assert!(tracker_fake_ip_proxy(&url, &loopback, &fake));
            let clash = "http://127.37.9.42:8080".parse().unwrap();
            assert!(tracker_fake_ip_proxy(&url, &clash, &fake));
            for bad in [
                "http://10.0.0.1:8080", "http://127.0.0.2:0",
                "socks5h://127.0.0.1:8080", "http://user@127.0.0.1:8080",
                "http://localhost:8080",
            ] {
                assert!(!tracker_fake_ip_proxy(&url, &bad.parse().unwrap(), &fake));
            }
            assert!(!tracker_fake_ip_proxy(&url, &clash, &[]));
            assert!(!tracker_fake_ip_proxy(&url, &clash, &[fake[0], "10.0.0.1:0".parse().unwrap()]));
            assert!(!tracker_fake_ip_proxy(&url, &clash, &[fake[0], "8.8.8.8:0".parse().unwrap()]));
        }
        for bad in [
            "http://t1.hloli.org/announce?x=y",
            "https://t1.hloli.org/other?x=y",
            "https://t1.hloli.org.evil.example/announce?x=y",
            "https://user@t1.hloli.org/announce?x=y",
            "https://t1.hloli.org:444/announce?x=y",
        ] {
            assert!(!tracker_fake_ip_proxy(&Url::parse(bad).unwrap(), &loopback, &fake));
        }
    }

    #[tokio::test]
    async fn tracker_fake_ip_uses_only_the_selected_loopback_connect_and_verifies_tls() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let bind = if cfg!(windows) { "127.37.9.42:0" } else { "127.0.0.1:0" };
        let listener = tokio::net::TcpListener::bind(bind).await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap()).parse().unwrap();
        let mut clients = TrackerClients::new().unwrap();
        clients.origin.test_choices = Some(vec![Some(proxy.clone()), None]);
        let fake = ["198.18.2.1:0".parse().unwrap(), "[2001:2::1]:0".parse().unwrap()];
        let url = Url::parse("https://t1.hloli.org/announce?info_hash=fixture").unwrap();
        let server = async {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 2048];
            let size = socket.read(&mut request).await.unwrap();
            let head = std::str::from_utf8(&request[..size]).unwrap();
            assert!(head.starts_with("CONNECT t1.hloli.org:443 "));
            assert!(!head.contains("info_hash"));
            socket.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\nnot TLS").await.unwrap();
        };
        let route = clients.route(&url, &fake, true, |_| true, std::future::pending()).await.unwrap();
        assert_eq!(route, TrackerRoute::Proxy(proxy.clone()));
        let client = clients.origin.proxy_client(Some(&proxy), url.host_str().unwrap()).unwrap();
        let request = client.get(url.clone()).send();
        let ((), result) = tokio::time::timeout(Duration::from_secs(3), async {
            tokio::join!(server, request)
        }).await.unwrap();
        assert!(result.is_err(), "invalid TLS must not be accepted");
        assert!(tokio::time::timeout(Duration::from_millis(100), listener.accept()).await.is_err());
        let no_dns = || async { panic!("ordinary answers must be resolved only once") };
        assert_eq!(clients.route(&url, &fake, false, |_| true, no_dns()).await.unwrap(),
            TrackerRoute::Pinned(fake.to_vec()));
        clients.origin.test_choices = Some(vec![None, Some(proxy)]);
        assert_eq!(clients.route(&url, &fake, true, |_| true, no_dns()).await.unwrap(),
            TrackerRoute::Pinned(fake.to_vec()));
        assert!(clients.route(&url, &fake, true, |_| false, no_dns()).await.is_err());
        clients.origin.test_choices = Some(vec![Some("http://192.168.1.2:8080".parse().unwrap())]);
        assert!(clients.route(&url, &fake, true, |_| true, no_dns()).await.is_err());
    }

    #[cfg(any(windows, target_vendor = "apple", target_os = "android"))]
    #[tokio::test]
    async fn tracker_system_ipv4_preserves_address_bytes_for_dual_stack_verification() {
        // Initialize Winsock locally. Numeric input lets the native resolver
        // run without contacting a tracker or a DNS server.
        let _socket = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
        let mut clients = TrackerClients::new().unwrap();
        clients.origin.test_choices = Some(vec![None]);
        let url = Url::parse("https://t1.hloli.org/announce?info_hash=fixture").unwrap();
        let a: SocketAddr = "198.18.2.7:0".parse().unwrap();
        let ula = "[fdfe:dcba:9876::7]:0".parse().unwrap();
        let route = clients.route(
            &url, &[a, ula], true, |ip| ip == a.ip(), crate::mobile::tracker_ipv4("198.18.2.7"),
        ).await.unwrap();
        assert_eq!(route, TrackerRoute::Pinned(vec![a]));
        assert!(crate::mobile::tracker_ipv4("198.18.2.7\0invalid").await.is_none());
    }

    #[tokio::test]
    async fn tracker_dual_stack_needs_matching_a_records_and_verified_vpn() {
        let mut clients = TrackerClients::new().unwrap();
        clients.origin.test_choices = Some(vec![None]);
        let url = Url::parse("https://t1.hloli.org/announce?info_hash=fixture").unwrap();
        let a: SocketAddr = "198.18.2.1:0".parse().unwrap();
        let b: SocketAddr = "198.19.1.2:0".parse().unwrap();
        let ula = "[fdfe:dcba:9876::1]:0".parse().unwrap();
        let pair = [a, b, ula];
        let same = || async { Some(vec![[198,19,1,2].into(), [198,18,2,1].into()]) };
        for auto in [true, false] {
            let route = clients.route(&url, &pair, auto, |ip| ip == a.ip(), same()).await.unwrap();
            assert_eq!(route, TrackerRoute::Pinned(vec![a]));
            assert!(clients.route(&url, &pair, auto, |_| false, same()).await.is_err());
            for reply in [None, Some(vec![[198,18,2,1].into()]), Some(vec![[198,18,2,1].into(), [8,8,8,8].into()])] {
                assert!(clients.route(&url, &pair, auto, |_| true, async { reply }).await.is_err());
            }
        }
        for bad in ["[fdfe:dcba:9876:1::1]:0", "127.0.0.1:0", "10.1.0.1:0", "8.8.8.8:0"] {
            let mixed = [a, b, ula, bad.parse().unwrap()];
            assert!(clients.route(&url, &mixed, true, |_| true, same()).await.is_err());
        }
        let proxy: Uri = "http://127.37.9.42:8080".parse().unwrap();
        clients.origin.test_choices = Some(vec![Some(proxy.clone())]);
        for auto in [true, false] {
            assert_eq!(clients.route(&url, &pair, auto, |_| true, same()).await.unwrap(),
                TrackerRoute::Proxy(proxy.clone()));
            assert!(clients.route(&url, &pair, auto, |ip| ip == a.ip(), same()).await.is_err());
            assert!(clients.route(&url, &pair, auto, |_| true, async { None }).await.is_err());
            assert!(clients.route(&url, &pair, auto, |_| true,
                async { Some(vec![[198,18,2,1].into()]) }).await.is_err());
        }
        clients.origin.test_choices = Some(vec![Some("http://10.0.0.1:8080".parse().unwrap())]);
        assert!(clients.route(&url, &pair, true, |_| true, same()).await.is_err());
    }

    #[tokio::test]
    async fn tracker_pins_the_checked_answer_and_refreshes_on_address_change() -> Result<()> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let clients = TrackerClients::new()?;
        for _ in 0..2 {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
            let client = clients.pinned("tracker.invalid", vec![listener.local_addr()?])?;
            let server = async {
                let (mut socket, _) = listener.accept().await?;
                let mut request = [0; 2048];
                let size = socket.read(&mut request).await?;
                assert!(std::str::from_utf8(&request[..size])?.to_lowercase().contains("host: tracker.invalid"));
                socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n").await?;
                Ok::<_, anyhow::Error>(())
            };
            let request = client.get("http://tracker.invalid/").send();
            let ((), response) = tokio::time::timeout(Duration::from_secs(3), async {
                tokio::try_join!(server, async { Ok::<_, anyhow::Error>(request.await?) })
            }).await??;
            assert_eq!(response.status(), StatusCode::OK);
        }
        Ok(())
    }

    #[tokio::test]
    async fn hls_fake_ip_only_uses_known_hosts_and_the_configured_loopback_tunnel() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let fake = [
            "198.18.2.1:0".parse().unwrap(),
            "[2001:2::1]:0".parse().unwrap(),
        ];
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap())
            .parse()
            .unwrap();
        for host in [
            "play.modujx16.com",
            "vip.ffzy-play.com",
            "vip.ffzy-play1.com",
            "vod.feifei-online.com",
            "vip.ffzy-play6.com",
            "svip.mgzywbofang.com",
            "v13.rstu6.com",
            "v5.qqqrst.com",
            "v5.rstuuv.com",
        ] {
            assert!(approve_proxy(host, &proxy, &fake, Use::Text).is_ok());
            assert!(approve_proxy(host, &proxy, &fake, Use::Segment).is_ok());
            assert!(approve_proxy(host, &proxy, &fake, Use::File).is_err());
            assert!(approve_proxy(host, &proxy, &fake, Use::Probe).is_err());
            for invalid in [
                "http://10.0.0.3:8080",
                "http://localhost:8080",
                "socks5h://127.0.0.1:7890",
                "http://user@127.0.0.1:7890",
            ] {
                assert!(approve_proxy(host, &invalid.parse().unwrap(), &fake, Use::Text).is_err());
            }
            let mixed = [fake[0], "192.168.0.1:0".parse().unwrap()];
            assert!(approve_proxy(host, &proxy, &mixed, Use::Text).is_err());
        }
        for host in [
            "play.modujx16.com.invalid",
            "other.modujx16.com",
            "play.modujx16.com.",
            "v01.rstu6.com",
            "v16.rstu6.com",
            "evil.snv1.tscjzy.com",
            "snv0.tscjzy.com",
        ] {
            assert!(approve_proxy(host, &proxy, &fake, Use::Segment).is_err());
        }
        for host in ["bf.modujx15.com", "snv13.tscjzy.com"] {
            assert!(approve_proxy(host, &proxy, &fake, Use::Text).is_err());
            assert!(approve_proxy(host, &proxy, &fake, Use::Segment).is_ok());
        }
        let mut origin = Origin::network_only().unwrap();
        origin.test_choices = Some(vec![Some(proxy)]);
        origin.test_answers = Some(fake.to_vec());
        let unknown = resolve("https://cdn.example/secret.m3u8?token=abc", None).unwrap();
        let failure = origin
            .get(&unknown, Mode::System, None, None, Use::Text)
            .await
            .err()
            .unwrap();
        let message = failure.to_string();
        assert!(message.contains("cdn.example") && message.contains("Fake-IP"));
        assert!(!message.contains("secret") && !message.contains("token"));
        for (host, usage) in [
            ("play.modujx15.com", Use::Text),
            ("bf.modujx15.com", Use::Segment),
        ] {
            let url = resolve(&format!("https://{host}/test"), None).unwrap();
            let server = async {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = vec![0u8; 1024];
                let size = socket.read(&mut request).await.unwrap();
                let head = std::str::from_utf8(&request[..size]).unwrap();
                assert!(head.starts_with(&format!("CONNECT {host}:443 ")), "{head}");
                socket
                    .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                    .await
                    .unwrap();
            };
            let request = origin.send(&url, Mode::System, None, None, usage);
            let (_, result) = tokio::time::timeout(Duration::from_secs(3), async {
                tokio::join!(server, request)
            })
            .await
            .unwrap();
            assert!(result.is_err());
        }
    }

    #[tokio::test]
    async fn direct_fake_ip_error_survives_the_http_client_error_chain() {
        let client = Origin::client()
            .dns_resolver(Arc::new(FakeDns))
            .build()
            .unwrap();
        let error = client
            .get("https://example.org/test")
            .send()
            .await
            .unwrap_err();
        assert!(
            caused_by_fake_ip(&error),
            "missing Fake-IP diagnosis: {error:?}"
        );
    }

    #[tokio::test]
    async fn automatic_fake_dns_falls_back_once_and_records_both_routes() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let mut origin = Origin::network_only().unwrap();
        origin.clients.lock().unwrap().direct = Origin::client()
            .dns_resolver(Arc::new(FakeDns))
            .build()
            .unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap())
            .parse()
            .unwrap();
        origin.test_choices = Some(vec![Some(proxy), None]);
        origin.test_answers = Some(vec!["198.18.0.1:0".parse().unwrap()]);
        origin.routes.lock().unwrap().insert(
            "archive.org".into(),
            Route {
                system: Sample {
                    measured: Some((Instant::now(), Duration::from_millis(50))),
                    failed: None,
                },
                ..Route::default()
            },
        );
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            loop {
                let mut bytes = [0; 1024];
                let n = socket.read(&mut bytes).await.unwrap();
                assert!(n > 0 && request.len() < 8192);
                request.extend_from_slice(&bytes[..n]);
                if request.windows(4).any(|window| window == b"\r\n\r\n") {
                    break;
                }
            }
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await
                .unwrap();
            assert!(
                tokio::time::timeout(Duration::from_millis(150), listener.accept())
                    .await
                    .is_err()
            );
            String::from_utf8(request).unwrap()
        });
        // A local plain HTTP fixture exercises the route logic without a real
        // remote endpoint. HTTPS CONNECT itself is covered by the next test.
        let url = Url::parse("http://archive.org/test").unwrap();
        let result = origin
            .send(&url, Mode::Auto, None, None, Use::Probe)
            .await
            .unwrap();
        assert_eq!(result.status, StatusCode::OK);
        let request = server.await.unwrap();
        assert!(
            request.starts_with("GET http://archive.org/test "),
            "{request}"
        );
        {
            let routes = origin.routes.lock().unwrap();
            let route = &routes["archive.org"];
            assert!(route.direct.failed.is_some());
            assert!(route.system.measured.is_some());
            assert!(route.system.failed.is_none());
            assert!(!route.preferred());
        }
        let error = origin
            .send(&url, Mode::Direct, None, None, Use::Probe)
            .await
            .err()
            .unwrap();
        assert!(error.downcast_ref::<FakeIpError>().is_some());

        // PAC DIRECT first, an unapproved origin, and explicit direct mode
        // must never connect to the proxy in response to a Fake-IP answer.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap())
            .parse()
            .unwrap();
        origin.test_choices = Some(vec![None, Some(proxy.clone())]);
        {
            let mut routes = origin.routes.lock().unwrap();
            let route = routes.get_mut("archive.org").unwrap();
            route.direct.failed = None;
            route.direct.measured = None;
        }
        let error = origin
            .send(&url, Mode::Auto, None, None, Use::Probe)
            .await
            .err()
            .unwrap();
        assert!(error.downcast_ref::<FakeIpError>().is_some());
        origin.test_choices = Some(vec![Some(proxy)]);
        origin.routes.lock().unwrap().insert(
            "untrusted.example".into(),
            Route {
                system: Sample {
                    measured: Some((Instant::now(), Duration::from_millis(50))),
                    failed: None,
                },
                ..Route::default()
            },
        );
        let other = Url::parse("http://untrusted.example/test").unwrap();
        let error = origin
            .send(&other, Mode::Auto, None, None, Use::Probe)
            .await
            .err()
            .unwrap();
        assert!(error.downcast_ref::<FakeIpError>().is_some());
        let error = origin
            .send(&url, Mode::Direct, None, None, Use::Probe)
            .await
            .err()
            .unwrap();
        assert!(error.downcast_ref::<FakeIpError>().is_some());
        assert!(
            tokio::time::timeout(Duration::from_millis(150), listener.accept())
                .await
                .is_err()
        );
    }

    // Route samples prefer the direct connection while choices describe each PAC result.
    fn preferred_direct_route(port: u16, choices: Vec<Option<Uri>>) -> Origin {
        let mut origin = Origin::network_only().unwrap();
        origin.clients.lock().unwrap().direct = Origin::client()
            .dns_resolver(Arc::new(LoopbackDns(port)))
            .build()
            .unwrap();
        origin.test_choices = Some(choices);
        origin.test_answers = Some(vec!["8.8.8.8:0".parse().unwrap()]);
        origin.routes.lock().unwrap().insert(
            "archive.org".into(),
            Route {
                system: Sample {
                    measured: Some((Instant::now(), Duration::from_millis(100))),
                    failed: None,
                },
                direct: Sample {
                    measured: Some((Instant::now(), Duration::from_millis(20))),
                    failed: None,
                },
                ..Route::default()
            },
        );
        origin
    }

    #[tokio::test]
    async fn fixed_proxy_connects_to_one_endpoint_and_keeps_secrets_out_of_connect() -> Result<()> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let direct = TcpListener::bind("127.0.0.1:0").await?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let address = listener.local_addr()?;
        let proxy: Uri = format!("http://{address}").parse()?;
        let url = resolve("https://archive.org/movie?ticket=private", None)?;
        let mut origin = preferred_direct_route(direct.local_addr()?.port(), vec![None]);
        for (mobile, mode, usage, rules) in [
            (false, Mode::Direct, Use::Text, serde_json::json!({})),
            (false, Mode::Auto, Use::Segment, serde_json::json!({})),
            (
                true,
                Mode::Auto,
                Use::File,
                serde_json::json!({"archive.org":"proxy"}),
            ),
            (
                true,
                Mode::System,
                Use::Probe,
                serde_json::json!({"archive.org":"system"}),
            ),
        ] {
            origin.mobile = mobile;
            if mobile {
                origin.test_choices = Some(vec![Some(proxy.clone()), None]);
            }
            let policy =
                serde_json::json!({"strict":false, "rules": rules, "proxy": address.to_string()});
            let plan = Plan::mobile(mode, Some(&policy))?;
            let serve = async {
                let (mut socket, _) = listener.accept().await?;
                let mut buf = [0; 4096];
                let mut used = 0;
                while !buf[..used].ends_with(b"\r\n\r\n") {
                    let count = socket.read(&mut buf[used..]).await?;
                    assert!(count > 0);
                    used += count;
                }
                let head = std::str::from_utf8(&buf[..used])?;
                assert!(head.starts_with("CONNECT archive.org:443 "));
                assert!(!head.contains("movie") && !head.contains("private"));
                assert!(!head.to_ascii_lowercase().contains("authorization"));
                if usage == Use::Probe {
                    socket.write_all(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n").await?;
                    return Ok::<_, anyhow::Error>(());
                }
                socket
                    .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                    .await?;
                assert_eq!(socket.read_u8().await?, 0x16, "expected TLS ClientHello");
                Ok(())
            };
            let request = origin.get(&url, plan, None, None, usage);
            let (served, response) = tokio::time::timeout(Duration::from_secs(4), async {
                tokio::join!(serve, request)
            })
            .await?;
            served?;
            assert!(matches!(response, Err(error) if error.is::<PolicyBlocked>()));
        }
        assert!(
            tokio::time::timeout(Duration::from_millis(100), direct.accept())
                .await
                .is_err()
        );
        Ok(())
    }

    #[tokio::test]
    async fn fixed_proxy_pools_are_isolated_across_exit_changes() -> Result<()> {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::TcpListener;

        let a = TcpListener::bind("127.0.0.1:0").await?;
        let b = TcpListener::bind("127.0.0.1:0").await?;
        let origin = preferred_direct_route(a.local_addr()?.port(), vec![None]);
        let plan = |listener: &TcpListener| -> Result<Plan> {
            let proxy = listener.local_addr()?.to_string();
            Plan::mobile(
                Mode::Direct,
                Some(&serde_json::json!({
                    "strict": false, "rules": {}, "proxy": proxy
                })),
            )
        };
        let first = plan(&a)?;
        let second = plan(&b)?;
        // Plain HTTP in this transport fixture lets the two loopback peers
        // reply on persistent connections without installing test certificates.
        let url = Url::parse("http://archive.org/test")?;
        let run = async {
            for (plan, expected) in [(first.clone(), b'A'), (second, b'B'), (first, b'A')] {
                let mut response = origin.get(&url, plan, None, None, Use::Segment).await?;
                assert_eq!(response.read(1, false).await?[0], expected);
            }
            Ok::<_, anyhow::Error>(())
        };
        let serve = |listener: TcpListener, marker, count| async move {
            let (socket, _) = listener.accept().await?;
            let mut socket = BufReader::new(socket);
            for _ in 0..count {
                let mut head = String::new();
                while !head.ends_with("\r\n\r\n") {
                    assert!(socket.read_line(&mut head).await? > 0);
                }
                assert!(head.starts_with("GET http://archive.org/test "));
                socket
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n")
                    .await?;
                socket.write_u8(marker).await?;
            }
            Ok::<_, anyhow::Error>(())
        };
        tokio::time::timeout(Duration::from_secs(4), async {
            tokio::try_join!(serve(a, b'A', 2), serve(b, b'B', 1), run)
        })
        .await??;
        Ok(())
    }

    #[tokio::test]
    async fn fixed_proxy_rejects_conflicts_and_never_falls_back_if_unavailable() -> Result<()> {
        use tokio::net::TcpListener;

        let other = TcpListener::bind("127.0.0.1:0").await?;
        let reserved = TcpListener::bind("127.0.0.1:0").await?;
        let address = reserved.local_addr()?;
        let fixed: Uri = format!("http://{address}").parse()?;
        let alternative: Uri = format!("http://{}", other.local_addr()?).parse()?;
        let url = resolve("https://archive.org/video", None)?;
        let mut origin = preferred_direct_route(other.local_addr()?.port(), vec![]);
        for rule in ["system", "proxy"] {
            let policy = serde_json::json!({
                "strict": false, "rules": {"archive.org": rule}, "proxy": address.to_string()
            });
            let plan = Plan::mobile(Mode::Direct, Some(&policy))?;
            for first in [
                None,
                Some(alternative.clone()),
                Some(format!("https://{address}").parse()?),
            ] {
                origin.test_choices = Some(vec![first, Some(fixed.clone())]);
                let result = origin.get(&url, plan.clone(), None, None, Use::File).await;
                assert!(matches!(result, Err(error) if error.is::<PolicyBlocked>()));
            }
        }
        assert!(
            tokio::time::timeout(Duration::from_millis(100), reserved.accept())
                .await
                .is_err()
        );
        drop(reserved);
        origin.test_choices = Some(vec![Some(fixed), Some(alternative), None]);
        for rules in [
            serde_json::json!({}),
            serde_json::json!({"archive.org": "system"}),
        ] {
            let policy =
                serde_json::json!({"strict": false, "rules": rules, "proxy": address.to_string()});
            let plan = Plan::mobile(Mode::Auto, Some(&policy))?;
            tokio::select! {
                _ = other.accept() => panic!("unexpected direct or alternate proxy connection"),
                result = origin.get(&url, plan, None, None, Use::Segment) => {
                    assert!(matches!(result, Err(error) if error.is::<PolicyBlocked>()));
                }
            }
        }
        assert!(
            tokio::time::timeout(Duration::from_millis(100), other.accept())
                .await
                .is_err()
        );
        Ok(())
    }

    #[tokio::test]
    async fn strict_playback_never_uses_direct_or_a_direct_pac_fallback() {
        let target = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = target.local_addr().unwrap().port();
        let unavailable = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", unavailable.local_addr().unwrap())
            .parse()
            .unwrap();
        drop(unavailable);
        let url = Url::parse("http://archive.org/test").unwrap();
        let strict = serde_json::json!({"strict": true, "rules": {}});
        for mode in [Mode::System, Mode::Direct, Mode::Auto] {
            let plan = Plan::mobile(mode, Some(&strict)).unwrap();
            let socks: Uri = format!("socks5://127.0.0.1:{port}").parse().unwrap();
            for choices in [
                vec![],
                vec![None],
                vec![None, Some(proxy.clone())],
                vec![Some(socks.clone()), Some(proxy.clone())],
            ] {
                let origin = preferred_direct_route(port, choices);
                let result = origin
                    .get(&url, plan.clone(), None, None, Use::Segment)
                    .await;
                assert!(matches!(result, Err(error) if error.is::<PolicyBlocked>()));
            }
            for fallback in [None, Some(socks)] {
                let origin = preferred_direct_route(port, vec![Some(proxy.clone()), fallback]);
                let request = origin.get(&url, plan.clone(), None, None, Use::Segment);
                tokio::select! {
                    biased;
                    _ = target.accept() => panic!("unexpected direct or SOCKS fallback"),
                    result = request => assert!(result.is_err()),
                }
            }
        }
        assert!(
            tokio::time::timeout(Duration::from_millis(100), target.accept())
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn automatic_tcp_failure_uses_proxy_and_cools_down_preferred_route() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let reserved = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = reserved.local_addr().unwrap().port();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        drop(reserved);
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap())
            .parse()
            .unwrap();
        let origin = preferred_direct_route(port, vec![Some(proxy), None]);
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 2048];
            let n = socket.read(&mut request).await.unwrap();
            assert!(String::from_utf8_lossy(&request[..n]).starts_with("GET http://archive.org/"));
            socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                .await
                .unwrap();
        });
        let url = Url::parse("http://archive.org/test").unwrap();
        assert_eq!(
            origin
                .send(&url, Mode::Auto, None, None, Use::Probe)
                .await
                .unwrap()
                .status,
            StatusCode::OK
        );
        server.await.unwrap();
        let routes = origin.routes.lock().unwrap();
        let route = &routes["archive.org"];
        assert!(route.direct.failed.is_some());
        assert!(!route.preferred());
        assert!(!route.direct.due(Instant::now()));
    }

    #[tokio::test]
    async fn tls_failure_does_not_retry_through_proxy() {
        let direct = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = direct.local_addr().unwrap().port();
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_uri = format!("http://{}", proxy.local_addr().unwrap()).parse().unwrap();
        let origin = preferred_direct_route(port, vec![Some(proxy_uri)]);
        let server = tokio::spawn(async move {
            let (socket, _) = direct.accept().await.unwrap();
            drop(socket);
        });
        let url = Url::parse("https://archive.org/test").unwrap();
        assert!(
            origin
                .send(&url, Mode::Auto, None, None, Use::Probe)
                .await
                .is_err()
        );
        server.await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(150), proxy.accept())
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn http_response_does_not_retry_through_proxy() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let direct = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = direct.local_addr().unwrap().port();
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_uri = format!("http://{}", proxy.local_addr().unwrap()).parse().unwrap();
        let origin = preferred_direct_route(port, vec![Some(proxy_uri)]);
        let server = tokio::spawn(async move {
            let (mut socket, _) = direct.accept().await.unwrap();
            let mut request = [0; 2048];
            assert!(socket.read(&mut request).await.unwrap() > 0);
            socket
                .write_all(
                    b"HTTP/1.1 503 Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .await
                .unwrap();
        });
        let url = Url::parse("http://archive.org/test").unwrap();
        assert_eq!(
            origin
                .send(&url, Mode::Auto, None, None, Use::Probe)
                .await
                .unwrap()
                .status,
            StatusCode::SERVICE_UNAVAILABLE
        );
        server.await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(150), proxy.accept())
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn system_direct_choice_does_not_repeat_failed_direct_connection() {
        let closed = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = closed.local_addr().unwrap().port();
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        drop(closed);
        let proxy_uri = format!("http://{}", proxy.local_addr().unwrap()).parse().unwrap();
        let origin = preferred_direct_route(port, vec![None, Some(proxy_uri)]);
        let url = Url::parse("http://archive.org/test").unwrap();
        assert!(
            origin
                .send(&url, Mode::Auto, None, None, Use::Probe)
                .await
                .is_err()
        );
        assert!(
            tokio::time::timeout(Duration::from_millis(150), proxy.accept())
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn accepted_fake_ip_uses_connect_with_original_hostname() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap())
            .parse()
            .unwrap();
        let fake = ["198.18.0.1:0".parse().unwrap()];
        assert!(approve_proxy("archive.org", &proxy, &fake, Use::Probe).is_ok());
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            loop {
                let mut buffer = [0u8; 1024];
                let read = socket.read(&mut buffer).await.unwrap();
                assert!(read > 0 && request.len() < 8192);
                request.extend_from_slice(&buffer[..read]);
                if request.windows(4).any(|window| window == b"\r\n\r\n") {
                    break;
                }
            }
            socket
                .write_all(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                .await
                .unwrap();
            String::from_utf8(request).unwrap()
        });
        let client = Origin::client()
            .proxy(Proxy::all(proxy.to_string()).unwrap())
            .dns_resolver(Arc::new(GuardedDns {
                trusted_proxy_host: Some("127.0.0.1".to_owned()),
                ..GuardedDns::default()
            }))
            .build()
            .unwrap();
        assert!(client.get("https://archive.org/test").send().await.is_err());
        let request = server.await.unwrap();
        assert!(request.starts_with("CONNECT archive.org:443 "), "{request}");
        assert!(!request.contains("198.18.0.1"));
    }

    #[tokio::test]
    async fn mobile_proxy_checks_each_origin_and_never_retries_after_tls() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let mut origin = Origin::with_platform(true).unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap()).parse().unwrap();
        origin.test_choices = Some(vec![Some(proxy.clone()), Some(proxy.clone())]);
        let fake: SocketAddr = "198.18.2.1:0".parse().unwrap();
        let public: SocketAddr = "8.8.8.8:0".parse().unwrap();
        let private: SocketAddr = "10.0.0.1:0".parse().unwrap();
        let url = resolve_mobile("https://play.modujx16.com/playlist", None).unwrap();
        for answers in [vec![fake, public], vec![private, public], vec![private, fake]] {
            origin.test_answers = Some(answers);
            assert!(origin.send_request(&url, Mode::System, Method::GET, None, None, Use::Text).await.is_err());
        }
        origin.test_answers = Some(vec![fake]);
        for target in ["https://unlisted.example/list", "https://127.0.0.1/private", "http://play.modujx16.com"] {
            let target = Url::parse(target).unwrap();
            assert!(origin.send_request(&target, Mode::System, Method::GET, None, None, Use::Text).await.is_err());
        }
        assert!(origin.send_request(&url, Mode::System, Method::GET, None, None, Use::File).await.is_err());
        let serve = async {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0; 4096];
            let mut end = 0;
            while !buf[..end].ends_with(b"\r\n\r\n") {
                let count = socket.read(&mut buf[end..]).await.unwrap();
                assert!(count > 0);
                end += count;
            }
            let header = std::str::from_utf8(&buf[..end]).unwrap();
            assert!(header.starts_with("CONNECT play.modujx16.com:443 "));
            assert!(!header.contains("playlist") && !header.contains("bytes="));
            socket.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await.unwrap();
            socket.read_exact(&mut buf[..5]).await.unwrap();
            assert_eq!(buf[0], 0x16);
            let n = usize::from(u16::from_be_bytes([buf[3], buf[4]]));
            let mut hello = vec![0; n];
            socket.read_exact(&mut hello).await.unwrap();
            let expected = b"play.modujx16.com";
            assert!(hello.windows(expected.len()).any(|name| name == expected));
            drop(socket);
            assert!(tokio::time::timeout(Duration::from_millis(180), listener.accept()).await.is_err());
        };
        let send = origin.send_request(&url, Mode::System, Method::HEAD, Some("bytes=1-"), None, Use::Text);
        let (_, result) = tokio::time::timeout(Duration::from_secs(4), async { tokio::join!(serve, send) })
            .await.unwrap();
        assert!(result.is_err());
    }

    #[test]
    fn media_clash_loopback_is_limited_to_bundled_hls() {
        let proxy: Uri = "http://127.42.17.8:43123".parse().unwrap();
        let fake = ["198.18.0.7:0".parse().unwrap()];
        for (host, usage) in [
            ("play.modujx16.com", Use::Text),
            ("bf.modujx16.com", Use::Segment),
            ("cdn.yzzy32-play.com", Use::Text),
        ] {
            assert!(approve_proxy(host, &proxy, &fake, usage).is_ok());
            for other in ["10.0.0.1:0", "8.8.8.8:0"] {
                let mixed = [fake[0], other.parse().unwrap()];
                assert!(approve_proxy(host, &proxy, &mixed, usage).is_err());
            }
        }
        for (host, usage) in [
            ("bf.modujx16.com", Use::Text),
            ("play.modujx16.com", Use::File),
            ("play.modujx16.com.example", Use::Text),
            ("archive.org", Use::Probe),
        ] {
            assert!(approve_proxy(host, &proxy, &fake, usage).is_err());
        }
        for invalid in [
            "http://127.42.17.8.example:8080", "http://127.42.8:8080", "http://10.0.0.1:8080",
            "http://user@127.42.17.8:8080", "socks5://127.42.17.8:8080",
        ] {
            let bad = invalid.parse().unwrap();
            assert!(approve_proxy("play.modujx16.com", &bad, &fake, Use::Text).is_err());
        }
    }

    #[test]
    fn fake_ip_proxy_rejects_untrusted_loopback_forms() {
        for invalid in [
            "http://127.0.0.1:0", "http://127.0.0.1:70000", "http://127.0.0.1:8080/path",
            "http://127.0.0.1:8080/?query", "http://proxy@127.0.0.1:8080",
            "http://127.0.0.2:8080", "http://[::ffff:127.0.0.1]:8080",
        ] {
            assert!(!invalid.parse::<Uri>().is_ok_and(|value| loopback_connect(&value, false)));
        }
    }

    #[tokio::test]
    async fn transport_supports_multiplexed_http2() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut connection = h2::server::handshake(socket).await.unwrap();
            for _ in 0..2 {
                let (request, mut response) = connection.accept().await.unwrap().unwrap();
                assert_eq!(request.version(), reqwest::Version::HTTP_2);
                let payload = Bytes::copy_from_slice(request.uri().path().as_bytes());
                let mut stream = response
                    .send_response(http::Response::new(()), false)
                    .unwrap();
                stream.send_data(payload, true).unwrap();
            }
            // Drive the protocol until both responses have been flushed; the
            // client is dropped after reading both streams.
            while connection.accept().await.is_some() {}
        });
        let client = Origin::client().http2_prior_knowledge().build().unwrap();
        let first = client.get(format!("http://{address}/first")).send();
        let second = client.get(format!("http://{address}/second")).send();
        // Pool both requests on one established connection.
        let first = first.await.unwrap();
        let second = second.await.unwrap();
        assert_eq!(first.version(), reqwest::Version::HTTP_2);
        assert_eq!(second.version(), reqwest::Version::HTTP_2);
        assert_eq!(first.bytes().await.unwrap().as_ref(), b"/first");
        assert_eq!(second.bytes().await.unwrap().as_ref(), b"/second");
        drop(client);
        server.await.unwrap();
    }
}
