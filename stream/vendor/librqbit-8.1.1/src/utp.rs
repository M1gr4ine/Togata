//! Session-local uTP endpoints. Only live BEP 55 requests may receive SYNs.
use anyhow::{ensure, Context};
use librqbit_utp::{SocketOpts, Transport, UtpSocket, UtpSocketUdp, UtpStream};
use parking_lot::Mutex;
use std::{
    collections::HashMap,
    future::Future,
    io,
    net::{Ipv4Addr, Ipv6Addr, SocketAddr},
    num::NonZeroUsize,
    sync::{Arc, Once, Weak},
    task::Poll,
    time::Duration,
};
use tokio::{
    net::UdpSocket,
    sync::{oneshot, OnceCell},
    time::timeout,
};
use tokio_util::sync::CancellationToken;

// The upstream UDP alias exposes its default clock/RNG only as a type argument.
// Reuse it unchanged with a transport that can reject unsolicited traffic.
trait WithFilteredUdp {
    type Socket;
}

impl<T, E> WithFilteredUdp for UtpSocket<T, E> {
    type Socket = UtpSocket<FilteredUdp, E>;
}

type Socket = <UtpSocketUdp as WithFilteredUdp>::Socket;
type Pending = Arc<Mutex<HashMap<SocketAddr, Request>>>;

struct Request {
    incoming: Option<oneshot::Sender<UtpStream>>,
    seen_syn: bool,
}

struct Registration<'a> {
    pending: &'a Pending,
    addr: SocketAddr,
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        self.pending.lock().remove(&self.addr);
    }
}

struct FilteredUdp {
    udp: UdpSocket,
    local: SocketAddr,
    pending: Pending,
}

impl Transport for FilteredUdp {
    async fn recv_from<'a>(&'a self, buf: &'a mut [u8]) -> io::Result<(usize, SocketAddr)> {
        loop {
            let (n, addr) = match self.udp.recv_from(buf).await {
                // ICMP port-unreachable for one peer must not kill all streams
                // on the same socket. Windows can also report WSAEMSGSIZE.
                Err(e)
                    if matches!(
                        e.kind(),
                        io::ErrorKind::ConnectionReset | io::ErrorKind::ConnectionRefused
                    ) || (cfg!(windows) && e.raw_os_error() == Some(10040)) =>
                {
                    continue
                }
                result => result?,
            };
            if n < 20 || buf[0] & 0x0f != 1 {
                continue;
            }
            // BEP 29 ST_SYN, version 1. Filter before the upstream accept
            // queue, so rejected addresses are neither cached nor answered.
            if buf[0] == 0x41 {
                let mut pending = self.pending.lock();
                let Some(request) = pending.get_mut(&addr) else {
                    continue;
                };
                if request.seen_syn {
                    continue;
                }
                request.seen_syn = true;
            }
            return Ok((n, addr));
        }
    }

    async fn send_to<'a>(&'a self, buf: &'a [u8], addr: SocketAddr) -> io::Result<usize> {
        self.udp.send_to(buf, addr).await
    }

    fn poll_send_to(
        &self,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
        addr: SocketAddr,
    ) -> Poll<io::Result<usize>> {
        self.udp.poll_send_to(cx, buf, addr)
    }

    fn bind_addr(&self) -> SocketAddr {
        self.local
    }
}

struct Endpoint {
    // The dispatch task owns the socket. A retained Session must not keep a
    // UDP port bound after cancellation or a dispatcher failure.
    socket: Weak<Socket>,
    pending: Pending,
    acceptor: Once,
    stop: CancellationToken,
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        // The upstream dispatcher itself owns an Arc to the socket.
        self.stop.cancel();
    }
}

impl Endpoint {
    async fn bind(local: SocketAddr, session: &CancellationToken) -> anyhow::Result<Self> {
        let udp = UdpSocket::bind(local).await.context("uTP bind failed")?;
        let local = udp.local_addr()?;
        let pending = Pending::default();
        let stop = session.child_token();
        let transport = FilteredUdp {
            udp,
            local,
            pending: pending.clone(),
        };
        let opts = SocketOpts {
            cancellation_token: stop.clone(),
            disable_nagle: true,
            dont_wait_for_lastack: true,
            max_live_vsocks: NonZeroUsize::new(64),
            vsock_rx_bufsize_bytes: NonZeroUsize::new(512 * 1024),
            vsock_tx_bufsize_bytes_max: NonZeroUsize::new(256 * 1024),
            ..Default::default()
        };
        let socket = Socket::new_with_opts(transport, Default::default(), opts)
            .map_err(|_| anyhow::anyhow!("uTP endpoint setup failed"))?;
        Ok(Self {
            socket: Arc::downgrade(&socket),
            pending,
            acceptor: Once::new(),
            stop,
        })
    }

    fn socket(&self) -> anyhow::Result<Arc<Socket>> {
        self.socket.upgrade().context("uTP endpoint closed")
    }

    fn start_acceptor(&self) -> anyhow::Result<()> {
        let socket = self.socket()?;
        self.acceptor.call_once(|| {
            let stop = self.stop.clone();
            let pending = self.pending.clone();
            tokio::spawn(async move {
                loop {
                    let stream = tokio::select! {
                        biased;
                        _ = stop.cancelled() => break,
                        result = socket.accept() => match result {
                            Ok(stream) => stream,
                            Err(_) => break,
                        },
                    };
                    let incoming = pending
                        .lock()
                        .get_mut(&stream.remote_addr())
                        .and_then(|req| req.incoming.take());
                    if let Some(tx) = incoming {
                        let _ = tx.send(stream);
                    }
                }
            });
        });
        Ok(())
    }

    async fn outgoing(&self, addr: SocketAddr) -> anyhow::Result<UtpStream> {
        self.socket()?
            .connect(addr)
            .await
            .map_err(|_| anyhow::anyhow!("uTP connection failed"))
    }

    async fn rendezvous(
        &self,
        addr: SocketAddr,
        prefer_incoming: bool,
    ) -> anyhow::Result<UtpStream> {
        let (tx, rx) = oneshot::channel();
        {
            let mut pending = self.pending.lock();
            ensure!(pending.len() < 16, "too many pending uTP rendezvous");
            ensure!(!pending.contains_key(&addr), "duplicate uTP rendezvous");
            pending.insert(
                addr,
                Request {
                    incoming: Some(tx),
                    seen_syn: false,
                },
            );
        }
        let _registration = Registration {
            pending: &self.pending,
            addr,
        };
        self.start_acceptor()?;
        let incoming = async { rx.await.context("uTP rendezvous cancelled") };
        let outgoing = self.outgoing(addr);
        if prefer_incoming {
            prefer(incoming, outgoing).await
        } else {
            prefer(outgoing, incoming).await
        }
    }
}

// Both peers send SYN. If both directions succeed, the initiator keeps the
// outgoing stream and the responder the corresponding incoming one.
async fn prefer<T>(
    first: impl Future<Output = anyhow::Result<T>>,
    second: impl Future<Output = anyhow::Result<T>>,
) -> anyhow::Result<T> {
    tokio::pin!(first, second);
    tokio::select! {
        biased;
        result = &mut first => match result {
            Ok(value) => Ok(value),
            Err(_) => second.await,
        },
        result = &mut second => {
            let Ok(alternate) = result else { return first.await };
            match timeout(Duration::from_millis(250), first).await {
                Ok(Ok(value)) => Ok(value),
                _ => Ok(alternate),
            }
        }
    }
}

// Never share a wildcard-bound socket with a loopback-only test or seeder.
#[derive(Default)]
pub(crate) struct Sockets {
    ipv4: OnceCell<Endpoint>,
    ipv6: OnceCell<Endpoint>,
    local_v4: OnceCell<Endpoint>,
    local_v6: OnceCell<Endpoint>,
}

impl std::fmt::Debug for Sockets {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("UtpSockets").finish_non_exhaustive()
    }
}

impl Sockets {
    async fn endpoint(
        &self,
        addr: SocketAddr,
        stop: &CancellationToken,
    ) -> anyhow::Result<&Endpoint> {
        let (cell, bind) = match (addr.is_ipv4(), addr.ip().is_loopback()) {
            (true, true) => (&self.local_v4, Ipv4Addr::LOCALHOST.into()),
            (false, true) => (&self.local_v6, Ipv6Addr::LOCALHOST.into()),
            (true, false) => (&self.ipv4, Ipv4Addr::UNSPECIFIED.into()),
            (false, false) => (&self.ipv6, Ipv6Addr::UNSPECIFIED.into()),
        };
        cell.get_or_try_init(|| Endpoint::bind(SocketAddr::new(bind, 0), stop))
            .await
    }

    pub(super) async fn connect(
        &self,
        addr: SocketAddr,
        stop: &CancellationToken,
        rendezvous: Option<bool>,
    ) -> anyhow::Result<UtpStream> {
        let endpoint = self.endpoint(addr, stop).await?;
        match rendezvous {
            Some(prefer_incoming) => endpoint.rendezvous(addr, prefer_incoming).await,
            None => endpoint.outgoing(addr).await,
        }
    }

    #[cfg(test)]
    pub(super) async fn local_addr(&self, stop: &CancellationToken) -> SocketAddr {
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        self.endpoint(addr, stop)
            .await
            .unwrap()
            .socket()
            .unwrap()
            .bind_addr()
    }

    #[cfg(test)]
    pub(super) fn initialized(&self) -> bool {
        self.ipv4.initialized()
            || self.ipv6.initialized()
            || self.local_v4.initialized()
            || self.local_v6.initialized()
    }
}
