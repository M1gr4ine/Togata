use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail, ensure};
use bytes::{Bytes, BytesMut};
use http::{HeaderMap, StatusCode, Uri, header};
#[cfg(not(windows))]
use hyper_util::client::proxy::matcher::Matcher;
use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use reqwest::{Client, Proxy};
use serde::Deserialize;
use url::{Host, Url};

use crate::Settings;

#[derive(Clone, Copy, Debug, Deserialize, Eq, Hash, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    System,
    Auto,
    Direct,
}

pub fn resolve(raw: &str, base: Option<&Url>) -> Result<Url> {
    resolve_https(raw, base, 4096, false)
}

pub fn resolve_mobile(raw: &str, base: Option<&Url>) -> Result<Url> {
    resolve_https(raw, base, 8192, true)
}

fn resolve_https(raw: &str, base: Option<&Url>, limit: usize, mobile: bool) -> Result<Url> {
    let bad_url = || anyhow!("播放源必须使用公开 HTTPS 域名和默认端口。");
    ensure!(
        !raw.is_empty()
            && raw.len() <= limit
            && !raw.contains(['\\', '#'])
            && !raw.contains("{$")
            && !raw.chars().any(|c| c.is_control() || c.is_whitespace()),
        bad_url()
    );
    if let Some(authority) = raw
        .strip_prefix("//")
        .or_else(|| raw.split_once("://").map(|(_, authority)| authority))
    {
        ensure!(
            !authority.split(['/', '?']).next().unwrap().contains('@'),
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
    let host = host.trim_end_matches('.');
    let Some((_, tld)) = host.rsplit_once('.') else {
        return Err(bad_url());
    };
    ensure!(
        !host.split('.').any(str::is_empty)
            && !(mobile && tld == "onion")
            && !matches!(
                tld,
                "local" | "localhost" | "internal" | "lan" | "home" | "arpa"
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
struct FakeIpError;

impl std::fmt::Display for FakeIpError {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str("播放源域名解析为 Fake-IP，当前线路无法安全连接。")
    }
}

impl std::error::Error for FakeIpError {}

fn fake_ip(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => matches!(ip.octets(), [198, 18 | 19, ..]),
        IpAddr::V6(ip) => matches!(ip.segments(), [0x2001, 2, 0, ..]),
    }
}

fn public_answers(addresses: &[SocketAddr]) -> Result<Vec<SocketAddr>> {
    // A fake address mixed with a private or reserved answer is ambiguous,
    // including on a direct route where another answer happens to be public.
    if addresses.iter().any(|addr| fake_ip(addr.ip()))
        && addresses
            .iter()
            .any(|addr| !fake_ip(addr.ip()) && !public_address(addr.ip()))
    {
        bail!("播放源解析到混合的 Fake-IP 和非公开网络地址。");
    }
    let public = addresses
        .iter()
        .copied()
        .filter(|addr| public_address(addr.ip()))
        .collect::<Vec<_>>();
    if public.is_empty() {
        if !addresses.is_empty() && addresses.iter().all(|addr| fake_ip(addr.ip())) {
            return Err(FakeIpError.into());
        }
        bail!("播放源解析到本机或非公开网络地址。");
    }
    Ok(public)
}

fn mobile_answers(
    answers: &[SocketAddr],
    vpn_routes: impl Fn(IpAddr) -> bool,
) -> Result<Vec<SocketAddr>> {
    ensure!(
        answers
            .iter()
            .all(|addr| public_address(addr.ip()) || fake_ip(addr.ip())),
        "播放源解析到本机或非公开网络地址。"
    );
    match public_answers(answers) {
        Err(error) if error.is::<FakeIpError>() => {
            let routed: Vec<_> = answers
                .iter()
                .copied()
                .filter(|addr| vpn_routes(addr.ip()))
                .collect();
            ensure!(!routed.is_empty(), error);
            Ok(routed)
        }
        resolved => resolved,
    }
}

pub fn direct_client(mobile: bool) -> Result<Client> {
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
            mobile,
            ..GuardedDns::default()
        }))
        .build()
        .context("无法初始化 HTTPS 客户端。")
}

async fn lookup(host: &str) -> Result<Vec<SocketAddr>> {
    Ok(tokio::net::lookup_host((host, 0))
        .await
        .context("播放源域名解析失败。")?
        .collect())
}

async fn resolve_public(host: &str) -> Result<Vec<SocketAddr>> {
    public_answers(&lookup(host).await?)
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
fn trusted_fake_ip_proxy(host: &str, proxy: &Uri, addresses: &[SocketAddr], usage: Use) -> bool {
    let bundled = matches!(
        host,
        "assets.science.nasa.gov"
            | "images-assets.nasa.gov"
            | "upload.wikimedia.org"
            | "archive.org"
            | "video.blender.org"
    );
    let loopback = proxy
        .host()
        .and_then(|host| host.trim_matches(['[', ']']).parse::<IpAddr>().ok())
        .is_some_and(|ip| {
            ip == IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
                || ip == IpAddr::V6(std::net::Ipv6Addr::LOCALHOST)
        });
    (bundled || bundled_hls_host(host, usage))
        && loopback
        && matches!(proxy.scheme_str(), Some("http" | "https"))
        && proxy
            .authority()
            .is_some_and(|authority| !authority.as_str().contains('@'))
        && !addresses.is_empty()
        && addresses.iter().all(|addr| fake_ip(addr.ip()))
}

fn approve_proxy(host: &str, proxy: &Uri, addresses: &[SocketAddr], usage: Use) -> Result<()> {
    if trusted_fake_ip_proxy(host, proxy, addresses, usage) {
        return Ok(());
    }
    public_answers(addresses).map(|_| ())
}

#[derive(Default)]
struct GuardedDns {
    trusted_proxy_host: Option<String>,
    mobile: bool,
}

impl Resolve for GuardedDns {
    fn resolve(&self, name: Name) -> Resolving {
        let trusted = self.trusted_proxy_host.as_ref().is_some_and(|proxy| {
            proxy
                .trim_end_matches('.')
                .eq_ignore_ascii_case(name.as_str().trim_end_matches('.'))
        });
        let mobile = self.mobile;
        Box::pin(async move {
            let host = name.as_str();
            let addresses = if trusted {
                tokio::net::lookup_host((host, 0))
                    .await
                    .map_err(|error| std::io::Error::new(std::io::ErrorKind::NotFound, error))?
                    .collect::<Vec<_>>()
            } else if mobile {
                let answers = lookup(host).await?;
                mobile_answers(&answers, crate::mobile::vpn_routes)?
            } else {
                resolve_public(host).await?
            };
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
    host: &'a str,
    direct: bool,
    started: Instant,
}

impl RouteTrial<'_> {
    fn record(&self, result: &std::result::Result<reqwest::Response, reqwest::Error>) {
        let mut routes = self.routes.lock().unwrap();
        routes
            .get_mut(self.host)
            .unwrap()
            .record(self.direct, self.started, result);
    }
}

impl Drop for RouteTrial<'_> {
    fn drop(&mut self) {
        self.routes
            .lock()
            .unwrap()
            .get_mut(self.host)
            .unwrap()
            .sampling = false;
    }
}

pub struct Origin {
    direct: Client,
    #[cfg(windows)]
    system: crate::pac::SystemProxy,
    #[cfg(not(windows))]
    system: Matcher,
    proxies: Mutex<HashMap<Uri, Client>>,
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
        Ok(Self {
            direct: direct_client(false)?,
            #[cfg(windows)]
            system: crate::pac::SystemProxy::new(),
            #[cfg(not(windows))]
            system: Matcher::from_system(),
            proxies: Default::default(),
            routes: Default::default(),
            #[cfg(test)]
            test_choices: None,
            #[cfg(test)]
            test_answers: None,
            #[cfg(feature = "fixture")]
            fixture: settings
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
                .transpose()?,
            #[cfg(feature = "fixture")]
            fixture_range: settings.fixture_range.clone(),
        })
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

    fn route<'a>(&'a self, host: &'a str) -> (bool, Option<RouteTrial<'a>>) {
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
        if route.sampling || route.retry.is_some_and(|retry| retry > now) {
            return (route.preferred(), None);
        }
        let direct = if route.system.due(now) {
            false
        } else if route.direct.due(now) {
            true
        } else {
            return (route.preferred(), None);
        };
        route.sampling = true;
        (
            direct,
            Some(RouteTrial {
                routes: &self.routes,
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
        #[cfg(windows)]
        {
            self.system.choices(uri).await
        }
        #[cfg(not(windows))]
        {
            Ok(vec![
                self.system.intercept(uri).map(|proxy| proxy.uri().clone()),
            ])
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
        host: &str,
        direct: bool,
        started: Instant,
        result: &std::result::Result<reqwest::Response, reqwest::Error>,
    ) {
        if let Some(route) = self.routes.lock().unwrap().get_mut(host) {
            route.record(direct, started, result);
        }
    }

    async fn send(
        &self,
        url: &Url,
        mode: Mode,
        range: Option<(u64, Option<u64>)>,
        validator: Option<&str>,
        use_case: Use,
    ) -> Result<Incoming> {
        #[cfg(feature = "fixture")]
        let mode = if self
            .fixture_range
            .as_ref()
            .is_some_and(|test| test.url == *url)
        {
            ensure!(
                use_case == Use::File && range.is_some(),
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
        let host = url.host_str().context("播放源没有域名。")?;
        let uri: Uri = url
            .as_str()
            .parse()
            .map_err(|_| anyhow!("播放源地址不受支持。"))?;
        let (direct, trial) = match mode {
            Mode::System => (false, None),
            Mode::Auto => self.route(host),
            Mode::Direct => (true, None),
        };
        let picks = if direct {
            vec![None]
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
                        if fallback_started.is_some()
                            && let Some(route) = self.routes.lock().unwrap().get_mut(host)
                        {
                            route.system.failed = Some(Instant::now());
                        }
                        return Err(error);
                    }
                }
            }
            let client = self.proxy_client(proxy.as_ref(), host)?;
            let mut request = client
                .get(url.clone())
                .header(header::ACCEPT_ENCODING, "identity");
            if let Some((from, to)) = range {
                let to = to.map_or_else(String::new, |to| to.to_string());
                request = request.header(header::RANGE, format!("bytes={from}-{to}"));
            }
            if let Some(value) = validator {
                request = request.header(header::IF_RANGE, value);
            }
            let response = request.send().await;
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
                self.record_route(host, true, direct_started, &response);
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
            if attempt.peek().is_none() || !response.as_ref().is_err_and(connection_unavailable) {
                break response;
            }
        };
        if let Some(started) = fallback_started {
            self.record_route(host, false, started, &received);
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
                self.record_route(host, direct, direct_started, &received);
            }
        }
        let response = received.map_err(|error| {
            if caused_by_fake_ip(&error) {
                anyhow!(FakeIpError)
            } else if error.is_timeout() {
                anyhow!("播放源请求超时。")
            } else if error.is_connect() {
                anyhow!("无法连接播放源，请检查网络或线路设置。")
            } else {
                anyhow!("播放源 HTTP 请求失败。")
            }
        })?;
        Ok(response.into())
    }

    fn proxy_client(&self, proxy: Option<&Uri>, origin_host: &str) -> Result<Client> {
        if let Some(proxy) = proxy {
            let proxy_host = proxy.host().context("系统代理缺少主机名。")?;
            ensure!(
                !proxy_host
                    .trim_end_matches('.')
                    .eq_ignore_ascii_case(origin_host.trim_end_matches('.')),
                "片源域名不能与系统代理目标相同。"
            );
            let mut proxies = self.proxies.lock().unwrap();
            if let Some(client) = proxies.get(proxy) {
                Ok(client.clone())
            } else {
                ensure!(
                    matches!(
                        proxy.scheme_str(),
                        Some("http" | "https" | "socks4" | "socks4a" | "socks5" | "socks5h")
                    ) && proxy
                        .authority()
                        .is_some_and(|authority| !authority.as_str().contains('@')),
                    "系统代理协议不支持，或地址包含账号口令。"
                );
                let config = Proxy::all(proxy.to_string()).context("系统代理地址无效。")?;
                let client = Self::client()
                    .proxy(config)
                    .dns_resolver(Arc::new(GuardedDns {
                        trusted_proxy_host: Some(proxy_host.to_owned()),
                        mobile: false,
                    }))
                    .build()
                    .context("无法初始化系统代理。")?;
                proxies.insert(proxy.clone(), client.clone());
                Ok(client)
            }
        } else {
            Ok(self.direct.clone())
        }
    }

    pub async fn get(
        &self,
        url: &Url,
        mode: Mode,
        range: Option<(u64, Option<u64>)>,
        validator: Option<&str>,
        use_case: Use,
    ) -> Result<Incoming> {
        let mut current = url.clone();
        for hop in 0..=3 {
            let response = match self.send(&current, mode, range, validator, use_case).await {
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

    pub async fn text(&self, url: &Url, mode: Mode, limit: usize) -> Result<(Url, String, usize)> {
        let mut response = self.get(url, mode, None, None, Use::Text).await?;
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
    let mut cause = Some(error);
    while let Some(current) = cause {
        if current.downcast_ref::<FakeIpError>().is_some() {
            return true;
        }
        cause = current.source();
    }
    false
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
        match &mut self.body {
            Body::Http(body) => body
                .chunk()
                .await
                .map_err(|_| anyhow!("播放源响应提前结束或读取超时。")),
            #[cfg(feature = "fixture")]
            Body::Fixture(body) => body.next().await,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mobile_dns_only_accepts_synthetic_answers_routed_by_the_active_vpn() {
        let source = resolve_mobile("https://cdn.example/film.mp4", None).unwrap();
        assert!(resolve_mobile("//test.onion/part.ts", Some(&source)).is_err());
        let fake: SocketAddr = "198.18.1.3:0".parse().unwrap();
        let fake_other: SocketAddr = "198.19.1.3:0".parse().unwrap();
        let public: SocketAddr = "8.8.8.8:0".parse().unwrap();
        let private: SocketAddr = "10.1.2.3:0".parse().unwrap();
        let vpn = |addr| addr == fake.ip();
        assert!(mobile_answers(&[fake], |_| false).is_err());
        assert!(mobile_answers(&[private, fake], vpn).is_err());
        assert!(mobile_answers(&[private, public], vpn).is_err());
        assert_eq!(mobile_answers(&[fake, fake_other], vpn).unwrap(), [fake]);
        assert_eq!(mobile_answers(&[fake, public], vpn).unwrap(), [public]);
        assert!(resolve_mobile("https://198.18.1.3/video", None).is_err());
        assert!(resolve_mobile("https://8.8.8.8/video", None).is_ok());
        assert!(resolve("https://8.8.8.8/video", None).is_err());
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
            public_answers(&fake)
                .unwrap_err()
                .downcast_ref::<FakeIpError>()
                .is_some()
        );
        assert!(public_answers(&answers(&["8.8.8.8"])).is_ok());
        // Every redirect target goes through resolve and its own proxy check.
        let base = resolve("https://archive.org/start", None).unwrap();
        let other = resolve("https://other.example/video", Some(&base)).unwrap();
        assert!(approve_proxy(other.host_str().unwrap(), &proxy, &fake, Use::Probe).is_err());
        assert!(resolve("https://127.0.0.1/video", Some(&base)).is_err());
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
        let settings = Settings {
            catalog: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
            #[cfg(feature = "fixture")]
            fixture_delay: 0,
            #[cfg(feature = "fixture")]
            fixture_stall: false,
            #[cfg(feature = "fixture")]
            fixture_trace: false,
        };
        let mut origin = Origin::new(&settings).unwrap();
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
        struct FakeDns;
        impl Resolve for FakeDns {
            fn resolve(&self, _: Name) -> Resolving {
                Box::pin(async { Err(FakeIpError.into()) })
            }
        }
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
        struct FakeDns;
        impl Resolve for FakeDns {
            fn resolve(&self, _: Name) -> Resolving {
                Box::pin(async { Err(FakeIpError.into()) })
            }
        }
        let settings = Settings {
            catalog: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
            #[cfg(feature = "fixture")]
            fixture_delay: 0,
            #[cfg(feature = "fixture")]
            fixture_stall: false,
            #[cfg(feature = "fixture")]
            fixture_trace: false,
        };
        let mut origin = Origin::new(&settings).unwrap();
        origin.direct = Origin::client()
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

    #[tokio::test]
    async fn automatic_tcp_failure_uses_proxy_and_cools_down_preferred_route() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        struct ClosedPort(u16);
        impl Resolve for ClosedPort {
            fn resolve(&self, _: Name) -> Resolving {
                let port = self.0;
                Box::pin(async move {
                    Ok(
                        Box::new(vec![SocketAddr::from(([127, 0, 0, 1], port))].into_iter())
                            as Addrs,
                    )
                })
            }
        }
        let reserved = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = reserved.local_addr().unwrap().port();
        drop(reserved);
        let settings = Settings {
            catalog: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
            #[cfg(feature = "fixture")]
            fixture_delay: 0,
            #[cfg(feature = "fixture")]
            fixture_stall: false,
            #[cfg(feature = "fixture")]
            fixture_trace: false,
        };
        let mut origin = Origin::new(&settings).unwrap();
        origin.direct = Origin::client()
            .dns_resolver(Arc::new(ClosedPort(port)))
            .build()
            .unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy: Uri = format!("http://{}", listener.local_addr().unwrap())
            .parse()
            .unwrap();
        origin.test_choices = Some(vec![Some(proxy), None]);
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
        struct LocalAddress(u16);
        impl Resolve for LocalAddress {
            fn resolve(&self, _: Name) -> Resolving {
                let port = self.0;
                Box::pin(async move {
                    Ok(
                        Box::new(vec![SocketAddr::from(([127, 0, 0, 1], port))].into_iter())
                            as Addrs,
                    )
                })
            }
        }
        let settings = Settings {
            catalog: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
            #[cfg(feature = "fixture")]
            fixture_delay: 0,
            #[cfg(feature = "fixture")]
            fixture_stall: false,
            #[cfg(feature = "fixture")]
            fixture_trace: false,
        };
        let mut origin = Origin::new(&settings).unwrap();
        let direct = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = direct.local_addr().unwrap().port();
        origin.direct = Origin::client()
            .dns_resolver(Arc::new(LocalAddress(port)))
            .build()
            .unwrap();
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        origin.test_choices = Some(vec![Some(
            format!("http://{}", proxy.local_addr().unwrap())
                .parse()
                .unwrap(),
        )]);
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
        struct LocalAddress(u16);
        impl Resolve for LocalAddress {
            fn resolve(&self, _: Name) -> Resolving {
                let port = self.0;
                Box::pin(async move {
                    Ok(
                        Box::new(vec![SocketAddr::from(([127, 0, 0, 1], port))].into_iter())
                            as Addrs,
                    )
                })
            }
        }
        let settings = Settings {
            catalog: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
            #[cfg(feature = "fixture")]
            fixture_delay: 0,
            #[cfg(feature = "fixture")]
            fixture_stall: false,
            #[cfg(feature = "fixture")]
            fixture_trace: false,
        };
        let mut origin = Origin::new(&settings).unwrap();
        let direct = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        origin.direct = Origin::client()
            .dns_resolver(Arc::new(LocalAddress(direct.local_addr().unwrap().port())))
            .build()
            .unwrap();
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        origin.test_choices = Some(vec![Some(
            format!("http://{}", proxy.local_addr().unwrap())
                .parse()
                .unwrap(),
        )]);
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
        struct ClosedPort(u16);
        impl Resolve for ClosedPort {
            fn resolve(&self, _: Name) -> Resolving {
                let port = self.0;
                Box::pin(async move {
                    Ok(
                        Box::new(vec![SocketAddr::from(([127, 0, 0, 1], port))].into_iter())
                            as Addrs,
                    )
                })
            }
        }
        let closed = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = closed.local_addr().unwrap().port();
        drop(closed);
        let settings = Settings {
            catalog: None,
            #[cfg(feature = "fixture")]
            fixture: None,
            #[cfg(feature = "fixture")]
            fixture_range: None,
            #[cfg(feature = "fixture")]
            fixture_delay: 0,
            #[cfg(feature = "fixture")]
            fixture_stall: false,
            #[cfg(feature = "fixture")]
            fixture_trace: false,
        };
        let mut origin = Origin::new(&settings).unwrap();
        origin.direct = Origin::client()
            .dns_resolver(Arc::new(ClosedPort(port)))
            .build()
            .unwrap();
        let proxy = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        origin.test_choices = Some(vec![
            None,
            Some(
                format!("http://{}", proxy.local_addr().unwrap())
                    .parse()
                    .unwrap(),
            ),
        ]);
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
                mobile: false,
            }))
            .build()
            .unwrap();
        assert!(client.get("https://archive.org/test").send().await.is_err());
        let request = server.await.unwrap();
        assert!(request.starts_with("CONNECT archive.org:443 "), "{request}");
        assert!(!request.contains("198.18.0.1"));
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
