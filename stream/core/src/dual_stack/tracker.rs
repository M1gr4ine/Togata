//! BEP 15. The pinned tracker-comms client only decodes IPv4 UDP records.
use super::{QUERY_TIMEOUT, compact, connect, public_peer};
use futures_util::{StreamExt, stream};
use librqbit::dht::Id20;
use std::net::SocketAddr;
use tokio::{
    net::{UdpSocket, lookup_host},
    time::timeout,
};
use url::Url;

const CONNECT: u32 = 0;
const ANNOUNCE: u32 = 1;
const PROTOCOL: u64 = 0x41727101980;
const NUM_WANT: u32 = 40;

pub(super) fn approved(trackers: &[String]) -> Vec<(String, u16)> {
    crate::TRACKERS
        .iter()
        .copied()
        .filter(|url| trackers.iter().any(|allowed| allowed.as_str() == *url))
        .filter_map(|url| {
            let parsed = Url::parse(url).ok()?;
            if parsed.scheme() != "udp" {
                return None;
            }
            Some((parsed.host_str()?.to_owned(), parsed.port()?))
        })
        .collect()
}

pub(super) fn peers(
    wire: Id20,
    trackers: Vec<(String, u16)>,
) -> impl stream::Stream<Item = SocketAddr> + Send {
    stream::iter(trackers)
        .map(move |endpoint| async move {
            timeout(QUERY_TIMEOUT * 2, async {
                let addr = lookup_host(endpoint)
                    .await
                    .ok()?
                    .find(|a| a.is_ipv6() && public_peer(*a))?;
                let socket = connect(addr).await?;
                exchange(&socket, wire).await
            })
            .await
            .ok()
            .flatten()
            .unwrap_or_default()
        })
        .buffer_unordered(3)
        .flat_map(stream::iter)
}

pub(super) async fn exchange(socket: &UdpSocket, wire: Id20) -> Option<Vec<SocketAddr>> {
    let mut tx = [0; 4];
    getrandom::fill(&mut tx).ok()?;
    let mut request = [0; 98];
    request[..8].copy_from_slice(&PROTOCOL.to_be_bytes());
    request[8..12].copy_from_slice(&CONNECT.to_be_bytes());
    request[12..16].copy_from_slice(&tx);
    socket.send(&request[..16]).await.ok()?;

    // One spare byte makes a truncated datagram detectable on platforms
    // that silently discard data beyond the end of the receive buffer.
    let mut response = [0; 4097];
    let size = socket.recv(&mut response).await.ok()?;
    if size < 16
        || size >= response.len()
        || response[..4] != CONNECT.to_be_bytes()
        || response[4..8] != tx
    {
        return None;
    }

    // No listening port, local address, user identifier or real file size.
    // Like librqbit without inbound connections, keep port and key at zero.
    getrandom::fill(&mut tx).ok()?;
    request[..8].copy_from_slice(&response[8..16]);
    request[8..12].copy_from_slice(&ANNOUNCE.to_be_bytes());
    request[12..16].copy_from_slice(&tx);
    request[16..36].copy_from_slice(&wire.0);
    request[36..44].copy_from_slice(b"-TG3100-");
    getrandom::fill(&mut request[44..56]).ok()?;
    request[64..72].copy_from_slice(&1u64.to_be_bytes());
    request[92..96].copy_from_slice(&NUM_WANT.to_be_bytes());
    socket.send(&request).await.ok()?;
    let size = socket.recv(&mut response).await.ok()?;
    if size >= response.len() {
        return None;
    }
    parse(&response[..size], tx)
}

pub(super) fn parse(reply: &[u8], tx: [u8; 4]) -> Option<Vec<SocketAddr>> {
    let (header, records) = reply.split_first_chunk::<20>()?;
    if header[..4] != ANNOUNCE.to_be_bytes() || header[4..8] != tx || records.len() % 18 != 0 {
        return None;
    }
    Some(
        records
            .chunks_exact(18)
            .filter_map(compact)
            .take(NUM_WANT as usize)
            .collect(),
    )
}
