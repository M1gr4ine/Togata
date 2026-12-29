use anyhow::Context;
use std::{net::SocketAddr, time::Duration};

#[path = "utp.rs"]
mod utp;

type Connection = (crate::mse::Reader, crate::mse::Writer, bool);

#[derive(Debug, Clone)]
pub(crate) struct SocksProxyConfig {
    pub host: String,
    pub port: u16,
    pub username_password: Option<(String, String)>,
}

impl SocksProxyConfig {
    pub fn parse(url: &str) -> anyhow::Result<Self> {
        let url = ::url::Url::parse(url).context("invalid proxy URL")?;
        if url.scheme() != "socks5" {
            anyhow::bail!("proxy URL should have socks5 scheme");
        }
        let host = url.host_str().context("missing host")?;
        let port = url.port().context("missing port")?;
        let up = url
            .password()
            .map(|p| (url.username().to_owned(), p.to_owned()));
        Ok(Self {
            host: host.to_owned(),
            port,
            username_password: up,
        })
    }

    async fn connect(
        &self,
        addr: SocketAddr,
    ) -> anyhow::Result<(
        impl tokio::io::AsyncRead + Unpin,
        impl tokio::io::AsyncWrite + Unpin,
    )> {
        let proxy_addr = (self.host.as_str(), self.port);

        let stream = if let Some((username, password)) = self.username_password.as_ref() {
            tokio_socks::tcp::Socks5Stream::connect_with_password(
                proxy_addr,
                addr,
                username.as_str(),
                password.as_str(),
            )
            .await
            .context("error connecting to proxy")?
        } else {
            tokio_socks::tcp::Socks5Stream::connect(proxy_addr, addr)
                .await
                .context("error connecting to proxy")?
        };

        Ok(tokio::io::split(stream))
    }
}

// Togata: share counters across simultaneous metadata requests and restarts.
#[derive(Debug, Default)]
pub(crate) struct StreamConnector {
    pub proxy_config: Option<SocksProxyConfig>,
    pub utp: utp::Sockets,
    pub enable_holepunch: bool,
    pub prefer_utp_after_tcp_eof: bool,
    pub loopback_only: bool,
    pub peer_allowed: Option<fn(std::net::IpAddr) -> bool>,
    pub stats: std::sync::Arc<crate::HandshakeStats>,
    pub quota: Option<std::sync::Arc<crate::PeerQuota>>,
    pub stop: tokio_util::sync::CancellationToken,
}

impl StreamConnector {
    // An address stream can remain open after the last peer stops, and a
    // cancelled session cannot publish any more torrent-state notifications.
    pub(crate) async fn until_quota<T>(
        &self,
        task: impl std::future::Future<Output = anyhow::Result<T>>,
    ) -> anyhow::Result<T> {
        let Some(q) = &self.quota else {
            return task.await;
        };
        let result = tokio::select! {
            biased;
            _ = q.wait_exhausted() => return Err(crate::PeerQuotaExceeded.into()),
            result = task => result,
        };
        // The task itself may have consumed the final bytes in this poll.
        q.check()?;
        result
    }

    // Togata: count peer bytes below MSE, frame parsing and all read-ahead.
    // SOCKS tunnelling itself is proxy control traffic, not peer traffic.
    fn peer_io(
        &self,
        r: impl tokio::io::AsyncRead + Send + Unpin + 'static,
        w: impl tokio::io::AsyncWrite + Send + Unpin + 'static,
    ) -> (crate::mse::Reader, crate::mse::Writer) {
        if let Some(q) = &self.quota {
            (
                Box::new(crate::PeerIo::new(r, Some(q.clone()))),
                Box::new(crate::PeerIo::new(w, Some(q.clone()))),
            )
        } else {
            (Box::new(r), Box::new(w))
        }
    }

    fn allowed(&self, addr: SocketAddr) -> bool {
        if let SocketAddr::V6(v6) = addr {
            if v6.ip().to_ipv4_mapped().is_some() || v6.scope_id() != 0 {
                return false;
            }
        }
        let ip = addr.ip();
        addr.port() != 0
            && !ip.is_unspecified()
            && !ip.is_multicast()
            && ip != std::net::Ipv4Addr::BROADCAST
            && (!self.loopback_only || ip.is_loopback())
            && self.peer_allowed.is_none_or(|allow| allow(ip))
    }

    pub(crate) fn utp_available(&self, addr: SocketAddr) -> bool {
        // A userspace uTP stack queues datagrams before PeerIo can charge the
        // stream. Strict probes therefore stay on the original metered path.
        self.quota.is_none()
            && self.proxy_config.is_none()
            && !self.stop.is_cancelled()
            && self.allowed(addr)
    }

    async fn dial_utp(
        &self,
        addr: SocketAddr,
        rendezvous: Option<bool>,
    ) -> anyhow::Result<Connection> {
        let stream = tokio::time::timeout(
            Duration::from_secs(3),
            self.utp.connect(addr, &self.stop, rendezvous),
        )
        .await
        .context("uTP connect timeout")??;
        let (r, w) = stream.split();
        Ok((Box::new(r), Box::new(w), true))
    }

    // Only BEP 55 rendezvous may accept the opposite direction. Regular
    // fallback never accepts incoming streams, even with holepunch enabled.
    pub(crate) async fn connect_utp(
        &self,
        addr: SocketAddr,
        prefer_incoming: bool,
    ) -> anyhow::Result<Connection> {
        anyhow::ensure!(
            self.enable_holepunch && self.utp_available(addr),
            "uTP rendezvous disabled"
        );
        tokio::select! {
            biased;
            _ = self.stop.cancelled() => anyhow::bail!("cancelled"),
            result = self.dial_utp(addr, Some(prefer_incoming)) => result,
        }
    }

    async fn dial_tcp(&self, addr: SocketAddr) -> anyhow::Result<Connection> {
        let (read, write) = if let Some(proxy) = self.proxy_config.as_ref() {
            let (r, w) = proxy.connect(addr).await?;
            self.peer_io(r, w)
        } else {
            let socket = tokio::net::TcpStream::connect(addr)
                .await
                .context("error connecting")?;
            socket.set_nodelay(true)?;
            let (r, w) = socket.into_split();
            self.peer_io(r, w)
        };
        Ok((read, write, false))
    }

    async fn dial(&self, addr: SocketAddr, retry_video_tcp_eof: bool) -> anyhow::Result<Connection> {
        anyhow::ensure!(self.allowed(addr), "peer address not allowed");
        let tcp = self.dial_tcp(addr);
        if !self.utp_available(addr) {
            return tcp.await;
        }
        let utp = self.dial_utp(addr, None);
        if retry_video_tcp_eof && self.prefer_utp_after_tcp_eof {
            // A fast TCP accept followed by EOF can otherwise win both dials.
            Self::race(utp, tcp, Duration::from_millis(250)).await
        } else {
            Self::race(tcp, utp, Duration::from_millis(350)).await
        }
    }

    // Keep the first dial alive when its head start expires. Only the
    // winning transport receives a handshake. Drop the other pending dial.
    async fn race(
        first: impl std::future::Future<Output = anyhow::Result<Connection>>,
        second: impl std::future::Future<Output = anyhow::Result<Connection>>,
        head_start: Duration,
    ) -> anyhow::Result<Connection> {
        tokio::pin!(first);
        tokio::select! {
            biased;
            result = &mut first => return match result {
                Ok(connection) => Ok(connection),
                Err(_) => second.await,
            },
            _ = tokio::time::sleep(head_start) => {}
        }
        tokio::pin!(second);
        tokio::select! {
            biased;
            result = &mut first => match result {
                Ok(connection) => Ok(connection),
                Err(_) => second.await,
            },
            result = &mut second => match result {
                Ok(connection) => Ok(connection),
                Err(_) => first.await,
            },
        }
    }

    pub async fn connect(&self, addr: SocketAddr) -> anyhow::Result<Connection> {
        self.connect_for_handshake(addr, false).await
    }

    pub(crate) async fn connect_for_handshake(
        &self,
        addr: SocketAddr,
        retry_video_tcp_eof: bool,
    ) -> anyhow::Result<Connection> {
        tokio::select! {
            biased;
            _ = self.stop.cancelled() => anyhow::bail!("cancelled"),
            result = self.until_quota(self.dial(addr, retry_video_tcp_eof)) => result,
        }
    }
}

impl crate::Session {
    /// Dial a peer using this session's cancellation, proxy and quota policy.
    /// The last value is true for uTP. The two halves are already metered.
    pub async fn connect_peer(
        &self,
        addr: SocketAddr,
    ) -> anyhow::Result<(crate::WireReader, crate::WireWriter, bool)> {
        self.connector.connect(addr).await
    }
}

#[cfg(test)]
#[path = "utp_tests.rs"]
mod utp_tests;
