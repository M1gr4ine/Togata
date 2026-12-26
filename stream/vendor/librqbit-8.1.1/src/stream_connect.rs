use std::net::SocketAddr;

use anyhow::Context;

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

    pub async fn connect(
        &self,
        addr: SocketAddr,
    ) -> anyhow::Result<(crate::mse::Reader, crate::mse::Writer)> {
        if let Some(q) = &self.quota {
            q.check()?;
        }
        if let Some(proxy) = self.proxy_config.as_ref() {
            let (r, w) = proxy.connect(addr).await?;
            return Ok(self.peer_io(r, w));
        }

        let (r, w) = tokio::net::TcpStream::connect(addr)
            .await
            .context("error connecting")?
            .into_split();
        Ok(self.peer_io(r, w))
    }
}
