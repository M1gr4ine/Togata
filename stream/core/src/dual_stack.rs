//! Extra, outbound-only peer discovery. The normal librqbit IPv4 stream
//! stays live independently. Dropping this stream drops every UDP exchange.

mod dht;
mod tracker;

#[cfg(test)]
mod tests;

use futures_util::{
    StreamExt,
    stream::{self, BoxStream},
};
use librqbit::dht::Id20;
use std::{
    collections::HashSet,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    time::Duration,
};
use togata_stream::mobile::is_public_peer;
use tokio::net::UdpSocket;
use tokio_util::sync::CancellationToken;

const QUERY_TIMEOUT: Duration = Duration::from_millis(1200);
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(6);
const MAX_PEERS: usize = 128;

pub(crate) fn public_ip(ip: IpAddr) -> bool {
    is_public_peer(ip)
        && match ip {
            // The relay accepts IPv4-mapped addresses as IPv4. BT must never
            // reinterpret the address family of an untrusted compact record.
            IpAddr::V6(v6) => v6.to_ipv4_mapped().is_none(),
            IpAddr::V4(v4) => !matches!(v4.octets(), [192, 88, 99, _]),
        }
}

pub(crate) fn public_peer(addr: SocketAddr) -> bool {
    addr.port() != 0
        && !matches!(addr, SocketAddr::V6(v6) if v6.scope_id() != 0)
        && public_ip(addr.ip())
}

/// Keep the order within each family. Even a full IPv4 list leaves room
/// for IPv6, without making a first IPv4 attempt wait on IPv6.
pub(crate) fn balanced(
    peers: impl IntoIterator<Item = SocketAddr>,
    limit: usize,
) -> Vec<SocketAddr> {
    if limit == 0 {
        return Vec::new();
    }
    let (mut v4, mut v6) = (Vec::new(), Vec::new());
    let mut seen = HashSet::new();
    for addr in peers {
        let family = if addr.is_ipv4() { &mut v4 } else { &mut v6 };
        if family.len() < limit && public_peer(addr) && seen.insert(addr) {
            family.push(addr);
        }
        if v4.len() >= limit.div_ceil(2) && v6.len() >= limit / 2 {
            break;
        }
    }
    let (mut v4, mut v6) = (v4.into_iter(), v6.into_iter());
    let mut result = Vec::new();
    while result.len() < limit {
        let next = if result.len() % 2 == 0 {
            v4.next().or_else(|| v6.next())
        } else {
            v6.next().or_else(|| v4.next())
        };
        let Some(addr) = next else { break };
        result.push(addr);
    }
    result
}

fn compact(bytes: &[u8]) -> Option<SocketAddr> {
    let (ip, port) = bytes.split_last_chunk::<2>()?;
    let ip = match ip.len() {
        4 => Ipv4Addr::from(<[u8; 4]>::try_from(ip).ok()?).into(),
        16 => Ipv6Addr::from(<[u8; 16]>::try_from(ip).ok()?).into(),
        _ => return None,
    };
    let addr = SocketAddr::new(ip, u16::from_be_bytes(*port));
    public_peer(addr).then_some(addr)
}

// Ask the OS to select a source for a documentation address. UDP connect
// sends no packet. Do not resolve anything or try another interface when
// the system route is missing or only supplies a non-public v6 source.
pub(crate) fn has_ipv6_route() -> bool {
    let Ok(socket) = std::net::UdpSocket::bind((Ipv6Addr::UNSPECIFIED, 0)) else {
        return false;
    };
    let target = Ipv6Addr::new(0x2001, 0xdb8, 0, 0, 0, 0, 0, 1);
    socket.connect((target, 1)).is_ok() && socket.local_addr().is_ok_and(public_peer)
}

// Pin each exchange to one checked destination. Connected UDP also rejects
// replies from a different source, including between the two tracker steps.
async fn connect(addr: SocketAddr) -> Option<UdpSocket> {
    if !public_peer(addr) {
        return None;
    }
    let local = match addr {
        SocketAddr::V4(_) => SocketAddr::from((Ipv4Addr::UNSPECIFIED, 0)),
        SocketAddr::V6(_) => SocketAddr::from((Ipv6Addr::UNSPECIFIED, 0)),
    };
    let socket = UdpSocket::bind(local).await.ok()?;
    socket.connect(addr).await.ok()?;
    if addr.is_ipv6() && !public_peer(socket.local_addr().ok()?) {
        return None;
    }
    Some(socket)
}

pub(crate) fn discover(
    wire: Id20,
    trackers: &[String],
    stop: CancellationToken,
) -> BoxStream<'static, SocketAddr> {
    let approved = tracker::approved(trackers);
    let peers = stream::select(dht::peers(wire), tracker::peers(wire, approved));
    bounded(peers.boxed(), stop, has_ipv6_route)
}

fn bounded(
    peers: BoxStream<'static, SocketAddr>,
    stop: CancellationToken,
    has_route: fn() -> bool,
) -> BoxStream<'static, SocketAddr> {
    async_stream::stream! {
        if stop.is_cancelled() || !has_route() {
            return;
        }
        let mut seen = HashSet::new();
        let mut peers = peers
            .take_until(stop.cancelled_owned())
            .take_until(tokio::time::sleep(LOOKUP_TIMEOUT))
            .boxed();
        while let Some(addr) = peers.next().await {
            if public_peer(addr) && seen.insert(addr) {
                yield addr;
                if seen.len() >= MAX_PEERS {
                    break;
                }
            }
        }
    }
    .boxed()
}
