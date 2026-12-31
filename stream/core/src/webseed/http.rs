//! Keep untrusted mirror URLs out of errors, redirects, proxy resolvers and logs.
use reqwest::{
    Client, StatusCode,
    dns::{Addrs, Name, Resolve, Resolving},
    header,
};
use std::{net::SocketAddr, sync::Arc, time::Duration};
use url::{Host, Url};

pub(super) const MAX_URL: usize = 8192;

fn domain(host: &str) -> bool {
    let Some((_, suffix)) = host.rsplit_once('.') else {
        return false;
    };
    host.len() <= 253
        && suffix.starts_with(|c: char| c.is_ascii_alphabetic())
        && !matches!(
            suffix,
            "local"
                | "localhost"
                | "internal"
                | "lan"
                | "home"
                | "arpa"
                | "onion"
                | "test"
                | "invalid"
                | "example"
                | "localdomain"
                | "corp"
        )
        && host.split('.').all(|part| {
            (1..=63).contains(&part.len())
                && !part.starts_with('-')
                && !part.ends_with('-')
                && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

pub(super) fn checked(raw: &str) -> Option<Url> {
    let (scheme, tail) = raw.split_once("://")?;
    let authority = tail.split(['/', '?']).next()?;
    if !(scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https"))
        || raw.len() > MAX_URL
        || authority.is_empty()
        || authority.contains(['@', '%'])
        || authority.ends_with(':')
        || raw.contains(['\\', '#'])
        || raw.chars().any(|c| c.is_control() || c.is_whitespace())
        || raw.match_indices('%').any(|(i, _)| {
            raw.get(i + 1..i + 3)
                .and_then(|n| u8::from_str_radix(n, 16).ok())
                .is_none_or(|b| b.is_ascii_control() || b == b'\\')
        })
    {
        return None;
    }
    let url = Url::parse(raw).ok()?;
    if url.as_str().len() > MAX_URL
        || !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    #[cfg(test)]
    if url.scheme() == "http"
        && url.host_str() == Some("127.0.0.1")
        && url
            .port()
            .is_some_and(|p| TEST_PORTS.lock().unwrap().contains(&p))
    {
        return Some(url);
    }
    (url.port().is_none() && matches!(url.host(), Some(Host::Domain(h)) if domain(h)))
        .then_some(url)
}

// The connector consumes this exact set, with no second name lookup. Reject
// mixed public/private answers and VPN synthetic ranges even on mobile.
pub(super) use togata_stream::mobile::public_webseed_answers as public_answers;

struct PublicDns;

#[derive(Debug)]
pub(super) struct DnsBlocked;

impl std::fmt::Display for DnsBlocked {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("WebSeed 地址不可用")
    }
}

impl std::error::Error for DnsBlocked {}

impl Resolve for PublicDns {
    fn resolve(&self, name: Name) -> Resolving {
        Box::pin(async move {
            let host = name.as_str();
            if !domain(host) {
                return Err(DnsBlocked.into());
            }
            // An absolute name avoids expanding it with local search domains.
            let fqdn = format!("{host}.");
            let addrs: Vec<_> = tokio::net::lookup_host((fqdn.as_str(), 0)).await?.collect();
            if !public_answers(&addrs) {
                return Err(DnsBlocked.into());
            }
            Ok(Box::new(addrs.into_iter()) as Addrs)
        })
    }
}

pub(super) fn client() -> Option<Client> {
    builder().build().ok()
}

fn builder() -> reqwest::ClientBuilder {
    Client::builder()
        // A forward proxy could resolve the untrusted name again. This only
        // configures this client; OS routing and VPN settings stay untouched.
        .no_proxy()
        .dns_resolver(Arc::new(PublicDns))
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .referer(false)
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .no_zstd()
        .pool_max_idle_per_host(4)
        .connect_timeout(Duration::from_secs(4))
        .read_timeout(Duration::from_secs(4))
}

#[derive(Default)]
pub(super) struct Routes(tokio::sync::Mutex<Option<Route>>);

struct Route {
    generation: u64,
    host: String,
    since: std::time::Instant,
    client: Client,
    kind: &'static str,
}

impl Routes {
    // Per-source and per-network. Reuse TLS connections between adjacent reads,
    // never share a proxy or a DNS override with a different mirror.
    pub(super) async fn for_url(
        &self,
        direct: &std::sync::Mutex<(u64, Client)>,
        url: &Url,
    ) -> Result<(Client, &'static str), Failure> {
        use togata_stream::mobile::{self, WebSeedRoute};
        if !mobile::trusted_webseed(url) {
            // An opted-in transfer may outlive the route that resolved the host.
            // A pooled socket would otherwise skip the new network's DNS checks.
            let mut pool = direct.lock().unwrap();
            let generation = crate::peer_pool::generation();
            if pool.0 != generation {
                *pool = (generation, client().ok_or(Failure::Connection)?);
            }
            return Ok((pool.1.clone(), "direct"));
        }
        let host = url.host_str().ok_or(Failure::DnsBlocked)?;
        let mut slot = self.0.lock().await;
        let generation = crate::peer_pool::generation();
        if let Some(route) = slot.as_ref()
            && route.generation == generation
            && route.host == host
            && route.since.elapsed() < Duration::from_secs(30)
        {
            return Ok((route.client.clone(), route.kind));
        }
        let fqdn = format!("{host}.");
        let answers: Vec<SocketAddr> = tokio::net::lookup_host((fqdn.as_str(), 0))
            .await
            .map_err(|_| Failure::Connection)?
            .collect();
        let (config, kind) = match mobile::webseed_route(url, &answers)
            .await
            .ok_or(Failure::DnsBlocked)?
        {
            WebSeedRoute::Direct => (builder().resolve_to_addrs(host, &answers), "direct"),
            WebSeedRoute::SystemProxy(proxy) => {
                let proxy = reqwest::Proxy::https(proxy).map_err(|_| Failure::DnsBlocked)?;
                (builder().proxy(proxy), "systemProxy")
            }
            WebSeedRoute::Tunnel(pinned) => (builder().resolve_to_addrs(host, &pinned), "tunnel"),
        };
        let client = config.build().map_err(|_| Failure::Connection)?;
        if crate::peer_pool::generation() != generation {
            return Err(Failure::Connection);
        }
        *slot = Some(Route {
            generation,
            host: host.to_owned(),
            since: std::time::Instant::now(),
            client: client.clone(),
            kind,
        });
        Ok((client, kind))
    }
}

// Never propagate a reqwest::Error: even innocuous framing errors can carry
// the signed request URL. Only timeouts merit a retry on the same mirror.
#[derive(Clone, Copy, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Failure {
    DnsBlocked,
    Connection,
    Timeout,
    Http,
    Range,
    Hash,
}

impl From<reqwest::Error> for Failure {
    fn from(error: reqwest::Error) -> Self {
        if error.is_timeout() {
            return Self::Timeout;
        }
        let mut cause = std::error::Error::source(&error);
        while let Some(inner) = cause {
            if inner.is::<DnsBlocked>() {
                return Self::DnsBlocked;
            }
            cause = inner.source();
        }
        if error.is_body() || error.is_decode() {
            Self::Range
        } else {
            Self::Connection
        }
    }
}

pub(super) async fn range(
    client: &Client,
    url: &Url,
    start: u64,
    data: &mut [u8],
    size: u64,
) -> Result<(), Failure> {
    let len = data.len();
    if len == 0 || len as u64 > size.saturating_sub(start) {
        return Err(Failure::Range);
    }
    let end = start + len as u64 - 1;
    let mut response = client
        .get(url.clone())
        .header(header::RANGE, format!("bytes={start}-{end}"))
        .header(header::ACCEPT_ENCODING, "identity")
        .send()
        .await?;
    if response.status() != StatusCode::PARTIAL_CONTENT {
        return Err(Failure::Http);
    }
    let headers = response.headers();
    if headers.contains_key(header::TRANSFER_ENCODING)
        || headers.contains_key(header::CONTENT_ENCODING)
        || headers.get_all(header::CONTENT_RANGE).iter().count() != 1
        || headers.get_all(header::CONTENT_LENGTH).iter().count() != 1
        || headers[header::CONTENT_RANGE].as_bytes()
            != format!("bytes {start}-{end}/{size}").as_bytes()
        || headers[header::CONTENT_LENGTH].as_bytes() != len.to_string().as_bytes()
    {
        return Err(Failure::Range);
    }
    let mut written = 0;
    while let Some(chunk) = response.chunk().await? {
        let end = written + chunk.len();
        data.get_mut(written..end)
            .ok_or(Failure::Range)?
            .copy_from_slice(&chunk);
        written = end;
    }
    (written == len).then_some(()).ok_or(Failure::Range)
}

#[cfg(test)]
static TEST_PORTS: std::sync::Mutex<Vec<u16>> = std::sync::Mutex::new(Vec::new());

#[cfg(test)]
pub(crate) struct TestSource(u16);

#[cfg(test)]
pub(crate) fn test_source(addr: SocketAddr) -> TestSource {
    assert_eq!(addr.ip(), std::net::Ipv4Addr::LOCALHOST);
    assert!(addr.port() > 0);
    TEST_PORTS.lock().unwrap().push(addr.port());
    TestSource(addr.port())
}

#[cfg(test)]
impl TestSource {
    pub(crate) fn url(&self) -> String {
        format!("http://127.0.0.1:{}/", self.0)
    }
}

#[cfg(test)]
impl Drop for TestSource {
    fn drop(&mut self) {
        let mut ports = TEST_PORTS.lock().unwrap();
        if let Some(index) = ports.iter().position(|port| *port == self.0) {
            ports.swap_remove(index);
        }
    }
}
