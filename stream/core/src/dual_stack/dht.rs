//! A bounded, read-only BEP 32 lookup alongside librqbit's IPv4 DHT.
//! Do not persist nodes, announce a port, or answer inbound queries.
use super::{QUERY_TIMEOUT, balanced, compact, connect, public_peer};
use futures_util::{FutureExt, StreamExt, future::BoxFuture, stream::FuturesUnordered};
use librqbit::dht::{DHT_BOOTSTRAP, Id20};
use librqbit_bencode::{BencodeValue, ByteBuf, dyn_from_bytes};
use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashSet},
    net::SocketAddr,
};
use tokio::{
    net::{UdpSocket, lookup_host},
    time::timeout,
};

const CONCURRENT: usize = 4;
const MAX_QUERIES: usize = 24;
const MAX_NODES: usize = 8;

#[derive(Default)]
pub(super) struct Reply {
    pub(super) nodes: Vec<([u8; 20], SocketAddr)>,
    pub(super) peers: Vec<SocketAddr>,
}

type Lookup = BoxFuture<'static, Option<Reply>>;

pub(super) fn peers(wire: Id20) -> impl futures_util::Stream<Item = SocketAddr> + Send {
    async_stream::stream! {
        let mut id = [0; 20];
        if getrandom::fill(&mut id).is_err() {
            return;
        }
        let roots = DHT_BOOTSTRAP.iter().take(CONCURRENT)
            .map(|&root| bootstrap(root, id).boxed()).collect();
        let peers = walk(wire, roots, move |addr| lookup(addr, id, wire).boxed());
        tokio::pin!(peers);
        while let Some(addr) = peers.next().await {
            yield addr;
        }
    }
}

async fn lookup(addr: SocketAddr, id: [u8; 20], wire: Id20) -> Option<Reply> {
    timeout(QUERY_TIMEOUT, async {
        let socket = connect(addr).await?;
        query(&socket, id, Some(wire)).await
    })
    .await
    .ok()
    .flatten()
}

pub(super) fn walk(
    wire: Id20,
    mut active: FuturesUnordered<Lookup>,
    mut lookup: impl FnMut(SocketAddr) -> Lookup,
) -> impl futures_util::Stream<Item = SocketAddr> {
    async_stream::stream! {
        let mut candidates = BinaryHeap::new();
        let mut queried = HashSet::new();
        while let Some(answer) = active.next().await {
            if let Some(answer) = answer {
                for addr in answer.peers {
                    yield addr;
                }
                for (mut distance, addr) in answer.nodes {
                    for (byte, target) in distance.iter_mut().zip(wire.0) {
                        *byte ^= target;
                    }
                    candidates.push(Reverse((distance, addr)));
                }
            }
            // Walk nearest first. A response cannot make us contact many
            // addresses on one /64, or spend unbounded time on a bad path.
            while active.len() < CONCURRENT && queried.len() < MAX_QUERIES {
                let Some(Reverse((_, addr))) = candidates.pop() else { break };
                let SocketAddr::V6(v6) = addr else { continue };
                if queried.insert(v6.ip().to_bits() >> 64) {
                    active.push(lookup(addr));
                }
            }
        }
    }
}

// Ask the existing bootstrap servers for IPv6 contacts. A v4-only bootstrap
// can also return nodes6. Never put the swarm hash into this bootstrap query.
async fn bootstrap(root: &'static str, id: [u8; 20]) -> Option<Reply> {
    timeout(QUERY_TIMEOUT, async {
        let addr = lookup_host(root)
            .await
            .ok()?
            .filter(|addr| public_peer(*addr))
            .min_by_key(|addr| addr.is_ipv4())?;
        let socket = connect(addr).await?;
        query(&socket, id, None).await
    })
    .await
    .ok()
    .flatten()
}

pub(super) async fn query(socket: &UdpSocket, id: [u8; 20], wire: Option<Id20>) -> Option<Reply> {
    let mut tx = [0; 4];
    getrandom::fill(&mut tx).ok()?;
    let mut request = Vec::with_capacity(128);
    request.extend_from_slice(b"d1:ad2:id20:");
    request.extend_from_slice(&id);
    if let Some(wire) = wire {
        request.extend_from_slice(b"9:info_hash20:");
        request.extend_from_slice(&wire.0);
        request.extend_from_slice(b"4:wantl2:n6ee1:q9:get_peers");
    } else {
        request.extend_from_slice(b"6:target20:");
        request.extend_from_slice(&id);
        request.extend_from_slice(b"4:wantl2:n6ee1:q9:find_node");
    }
    request.extend_from_slice(b"2:roi1e1:t4:");
    request.extend_from_slice(&tx);
    request.extend_from_slice(b"1:y1:qe");
    socket.send(&request).await.ok()?;
    let mut response = [0; 2049];
    let size = socket.recv(&mut response).await.ok()?;
    parse(&response[..size], tx, wire.is_some())
}

pub(super) fn parse(data: &[u8], tx: [u8; 4], get_peers: bool) -> Option<Reply> {
    if data.len() > 2048 {
        return None;
    }
    crate::manifest::validate_encoding(data).ok()?;
    let BencodeValue::Dict(message) = dyn_from_bytes::<ByteBuf>(data).ok()? else {
        return None;
    };
    if message.get(&ByteBuf(b"y"))? != &BencodeValue::Bytes(ByteBuf(b"r"))
        || message.get(&ByteBuf(b"t"))? != &BencodeValue::Bytes(ByteBuf(&tx))
        || message.contains_key(&ByteBuf(b"e"))
    {
        return None;
    }
    let BencodeValue::Dict(values) = message.get(&ByteBuf(b"r"))? else {
        return None;
    };
    let BencodeValue::Bytes(id) = values.get(&ByteBuf(b"id"))? else {
        return None;
    };
    if id.0.len() != 20 {
        return None;
    }
    let mut reply = Reply::default();
    if let Some(nodes) = values.get(&ByteBuf(b"nodes6")) {
        let BencodeValue::Bytes(nodes) = nodes else {
            return None;
        };
        if nodes.0.len() % 38 != 0 {
            return None;
        }
        for record in nodes.0.chunks_exact(38).take(MAX_NODES) {
            if let Some(addr) = compact(&record[20..]) {
                reply.nodes.push((record[..20].try_into().ok()?, addr));
            }
        }
    }
    if get_peers && let Some(peers) = values.get(&ByteBuf(b"values")) {
        let BencodeValue::List(peers) = peers else {
            return None;
        };
        // BEP 32 allows 6- and 18-byte records in the same list.
        reply.peers = balanced(
            peers.iter().filter_map(|value| match value {
                BencodeValue::Bytes(bytes) => compact(bytes.0),
                _ => None,
            }),
            40,
        );
    }
    Some(reply)
}
