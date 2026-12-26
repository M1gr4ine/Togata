//! Opt-in TCP for playback. An unavailable listener must not stop downloads.
use std::{
    io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    ops::Range,
    sync::Arc,
    time::Duration,
};

use futures::{stream::FuturesUnordered, StreamExt};
use parking_lot::RwLock;
use socket2::{Domain, Socket, Type};
use tokio::net::{TcpListener, TcpStream};
use tokio_util::sync::CancellationToken;

#[path = "inbound_gateway.rs"]
mod gateway;
#[path = "inbound_mapping.rs"]
mod mapping;

pub(super) struct Listeners {
    v4: Option<TcpListener>,
    v6: Option<TcpListener>,
}

fn listen(ip: IpAddr, port: u16) -> io::Result<TcpListener> {
    let addr = SocketAddr::new(ip, port);
    let socket = Socket::new(Domain::for_address(addr), Type::STREAM, None)?;
    // Keep both address families explicit on every OS. This also prevents
    // IPv4-mapped addresses from sidestepping the peer filter.
    if ip.is_ipv6() {
        socket.set_only_v6(true)?;
    }
    socket.set_nonblocking(true)?;
    socket.bind(&addr.into())?;
    socket.listen(128)?;
    TcpListener::from_std(socket.into())
}

impl Listeners {
    fn bind(ports: Range<u16>, loopback: bool) -> Option<(Self, u16)> {
        let v4 = if loopback {
            Ipv4Addr::LOCALHOST
        } else {
            Ipv4Addr::UNSPECIFIED
        };
        let v6 = if loopback {
            Ipv6Addr::LOCALHOST
        } else {
            Ipv6Addr::UNSPECIFIED
        };
        // Try the same actual ephemeral port on both families. Keep a usable
        // single-family fallback, but never advertise a conflicting IPv4 port.
        let mut fallback = None;
        for port in ports {
            let first = match listen(v4.into(), port) {
                Ok(l) => l,
                Err(e) if e.kind() == io::ErrorKind::AddrInUse => continue,
                Err(_) => {
                    if fallback.is_none() {
                        if let Ok(l) = listen(v6.into(), port) {
                            let bound = l.local_addr().ok()?.port();
                            fallback = Some((
                                Self {
                                    v4: None,
                                    v6: Some(l),
                                },
                                bound,
                            ));
                        }
                    }
                    continue;
                }
            };
            let bound = first.local_addr().ok()?.port();
            let second = listen(v6.into(), bound).ok();
            let pair = Self {
                v4: Some(first),
                v6: second,
            };
            if pair.v6.is_some() {
                return Some((pair, bound));
            }
            if fallback.is_none() {
                fallback = Some((pair, bound));
            }
        }
        fallback
    }

    async fn accept(&self) -> io::Result<(TcpStream, SocketAddr)> {
        match (&self.v4, &self.v6) {
            (Some(v4), Some(v6)) => tokio::select! {
                r = v4.accept() => r,
                r = v6.accept() => r,
            },
            (Some(l), None) | (None, Some(l)) => l.accept().await,
            (None, None) => unreachable!("empty listener set"),
        }
    }

    pub(super) async fn serve<F>(&self, check: impl Fn(TcpStream, SocketAddr) -> F)
    where
        F: std::future::Future<Output = ()>,
    {
        let mut pending = FuturesUnordered::new();
        loop {
            tokio::select! {
                result = self.accept(), if pending.len() < 32 => match result {
                    Ok((stream, peer)) => pending.push(check(stream, peer)),
                    Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
                },
                // Always consume failures too, even when accept is disabled.
                _ = pending.next(), if !pending.is_empty() => {}
            }
        }
    }
}

pub(super) struct Inbound {
    pub(super) port: Option<u16>,
    pub(super) status: &'static str,
    mapping: Arc<RwLock<&'static str>>,
    cleanup: Option<CancellationToken>,
}

impl Inbound {
    pub(super) fn bind(
        ports: Option<Range<u16>>,
        loopback: bool,
        map: bool,
    ) -> (Self, Option<Listeners>) {
        let mut state = Self {
            port: None,
            status: "off",
            mapping: Arc::new(RwLock::new("off")),
            cleanup: None,
        };
        let Some(ports) = ports else {
            return (state, None);
        };
        let Some((listeners, port)) = Listeners::bind(ports, loopback) else {
            state.status = "failed";
            return (state, None);
        };
        state.port = Some(port);
        state.status = match (listeners.v4.is_some(), listeners.v6.is_some()) {
            (true, true) => "dual",
            (true, false) => "ipv4",
            _ => "ipv6",
        };
        if map && !loopback {
            if listeners.v4.is_some() {
                *state.mapping.write() = "pending";
                state.cleanup = Some(CancellationToken::new());
            } else {
                *state.mapping.write() = "failed";
            }
        }
        (state, Some(listeners))
    }

    pub(super) fn mapping_status(&self) -> &'static str {
        *self.mapping.read()
    }

    pub(super) fn start_mapping(&self, stop: CancellationToken, gateway: Option<gateway::Lookup>) {
        let (Some(port), Some(done)) = (self.port, self.cleanup.clone()) else {
            return;
        };
        let status = self.mapping.clone();
        // Session::spawn aborts on cancellation. This worker must instead
        // finish an outstanding Add, check ownership and issue Delete.
        let guard = done.drop_guard();
        tokio::spawn(async move {
            let _guard = guard;
            let result = mapping::run(port, gateway, &stop, &status).await;
            *status.write() = if result.is_ok() { "closed" } else { "failed" };
        });
    }

    pub(super) async fn wait_for_cleanup(&self) {
        if let Some(done) = &self.cleanup {
            let _ = tokio::time::timeout(Duration::from_secs(7), done.cancelled()).await;
        }
    }
}
