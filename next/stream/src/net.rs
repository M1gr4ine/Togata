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
    let bad_url = || anyhow!("播放源必须使用公开 HTTPS 域名和默认端口。");
    ensure!(
        !raw.is_empty()
            && raw.len() <= 4096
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
            && url.as_str().len() <= 4096
            && !percent_encoding::percent_decode_str(url.as_str()).any(|b| b.is_ascii_control()),
        bad_url()
    );
    let Some(Host::Domain(host)) = url.host() else {
        return Err(bad_url());
    };
    let host = host.trim_end_matches('.');
    let Some((_, tld)) = host.rsplit_once('.') else {
        return Err(bad_url());
    };
    ensure!(
        !host.split('.').any(str::is_empty)
            && !matches!(
                tld,
                "local" | "localhost" | "internal" | "lan" | "home" | "arpa"
            ),
        bad_url()
    );
    Ok(url)
}

fn public_address(address: IpAddr) -> bool {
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

async fn resolve_public(host: &str) -> Result<Vec<SocketAddr>> {
    let addresses = tokio::net::lookup_host((host, 0))
        .await
        .context("播放源域名解析失败。")?
        .filter(|addr| public_address(addr.ip()))
        .collect::<Vec<_>>();
    ensure!(!addresses.is_empty(), "播放源解析到本机或非公开网络地址。");
    Ok(addresses)
}

#[derive(Default)]
struct GuardedDns {
    trusted_proxy_host: Option<String>,
}

impl Resolve for GuardedDns {
    fn resolve(&self, name: Name) -> Resolving {
        let trusted = self.trusted_proxy_host.as_ref().is_some_and(|proxy| {
            proxy
                .trim_end_matches('.')
                .eq_ignore_ascii_case(name.as_str().trim_end_matches('.'))
        });
        Box::pin(async move {
            let host = name.as_str();
            let addresses = if trusted {
                tokio::net::lookup_host((host, 0))
                    .await
                    .map_err(|error| std::io::Error::new(std::io::ErrorKind::NotFound, error))?
                    .collect::<Vec<_>>()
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
        let route = routes.get_mut(self.host).unwrap();
        let sample = if self.direct {
            &mut route.direct
        } else {
            &mut route.system
        };
        let now = Instant::now();
        match result {
            Ok(response) if response.status().is_success() => {
                let elapsed = now - self.started;
                sample.measured = Some((
                    now,
                    sample
                        .measured
                        .map_or(elapsed, |(_, last)| (last + elapsed) / 2),
                ));
                sample.failed = None;
            }
            Err(error) if connection_unavailable(error) || error.is_timeout() => {
                sample.failed = Some(now)
            }
            _ => route.retry = Some(now + Duration::from_secs(60)),
        }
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
            direct: Self::client()
                .dns_resolver(Arc::new(GuardedDns::default()))
                .build()
                .context("无法初始化 HTTPS 客户端。")?,
            #[cfg(windows)]
            system: crate::pac::SystemProxy::new(),
            #[cfg(not(windows))]
            system: Matcher::from_system(),
            proxies: Default::default(),
            routes: Default::default(),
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

    async fn send(
        &self,
        url: &Url,
        mode: Mode,
        range: Option<(u64, Option<u64>)>,
        validator: Option<&str>,
        #[allow(unused_variables)] use_case: Use,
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
            #[cfg(windows)]
            let picks = self.system.choices(&uri).await?;
            #[cfg(not(windows))]
            let picks = vec![self.system.intercept(&uri).map(|proxy| proxy.uri().clone())];
            picks
        };
        if picks.iter().any(Option::is_some) {
            // A trusted, user-configured proxy is the one exception to checking
            // the socket target. Catalog URLs must still resolve publicly.
            tokio::time::timeout(Duration::from_secs(6), resolve_public(host))
                .await
                .context("播放源域名解析超时。")??;
        }
        let mut attempt = picks.into_iter().peekable();
        let received = loop {
            let proxy = attempt.next().context("系统没有返回可用的播放线路。")?;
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
            if attempt.peek().is_none() || !response.as_ref().is_err_and(connection_unavailable) {
                break response;
            }
        };
        if let Some(trial) = trial {
            trial.record(&received);
        }
        let response = received.map_err(|error| {
            if error.is_timeout() {
                anyhow!("播放源请求超时。")
            } else if error.is_connect() {
                anyhow!("无法连接播放源，请检查网络或线路设置。")
            } else {
                anyhow!("播放源 HTTP 请求失败。")
            }
        })?;
        Ok(Incoming {
            url: url.clone(),
            status: response.status(),
            headers: response.headers().clone(),
            body: Body::Http(response),
        })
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
            let response = self
                .send(&current, mode, range, validator, use_case)
                .await?;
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
