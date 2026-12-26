use super::*;
use librqbit_bencode::{BencodeValue, ByteBuf, dyn_from_bytes};
use tokio::time::timeout;

const V4: &str = "8.8.8.8:6881";
const V6: &str = "[2606:4700:4700::1111]:6881";

fn record(addr: &str) -> Vec<u8> {
    let addr: SocketAddr = addr.parse().unwrap();
    let mut bytes = match addr {
        SocketAddr::V4(a) => a.ip().octets().to_vec(),
        SocketAddr::V6(a) => a.ip().octets().to_vec(),
    };
    bytes.extend_from_slice(&addr.port().to_be_bytes());
    bytes
}

#[test]
fn public_records_only() {
    for addr in [
        "0.0.0.0:80",
        "127.0.0.1:80",
        "192.168.1.1:80",
        "192.88.99.1:80",
        "100.64.0.1:80",
        "198.18.0.1:80",
        "8.8.8.8:0",
        "[::]:80",
        "[::1]:80",
        "[::ffff:8.8.8.8]:80",
        "[::ffff:127.0.0.1]:80",
        "[64:ff9b::808:808]:80",
        "[fc00::1]:80",
        "[fe80::1]:80",
        "[ff02::1]:80",
        "[2001:db8::1]:80",
        "[2002:808:808::1]:80",
        "[2606:4700::1]:0",
    ] {
        assert!(!public_peer(addr.parse().unwrap()));
        assert!(compact(&record(addr)).is_none());
    }
    assert!(!public_peer("[2606:4700::1%2]:80".parse().unwrap()));
    assert!(compact(&[0; 17]).is_none());
    assert!(compact(&[0; 19]).is_none());
}

#[test]
fn late_ipv6_is_preserved_and_one_family_can_fill_all_slots() {
    let v4 = V4.parse::<SocketAddr>().unwrap();
    let v6 = V6.parse::<SocketAddr>().unwrap();
    let other = "8.8.4.4:80".parse().unwrap();
    let many = (1..=60).map(|port| SocketAddr::new(v4.ip(), port));
    let result = balanced(many.chain([v6, v6]), 40);
    assert_eq!(result.len(), 40);
    assert_eq!(result[0].port(), 1);
    assert_eq!(result[1], v6);
    assert_eq!(result[39].port(), 39);
    assert_eq!(balanced([v6, v4, other], 1), [v4]);
    assert_eq!(balanced([v4, v4, other], 4), [v4, other]);
    assert_eq!(balanced([v6, v6], 4), [v6]);
    assert!(balanced([v6], 0).is_empty());
}

fn dht_answer(tx: [u8; 4]) -> Vec<u8> {
    let mut r = b"d1:rd2:id20:abcdefghijklmnopqrst6:nodes676:".to_vec();
    for addr in [V6, "[::1]:80"] {
        r.extend_from_slice(&[6; 20]);
        r.extend(record(addr));
    }
    r.extend_from_slice(b"6:valuesl18:");
    r.extend(record(V6));
    r.extend_from_slice(b"6:");
    r.extend(record(V4));
    r.extend_from_slice(b"18:");
    r.extend(record("[::ffff:8.8.8.8]:6881"));
    r.extend_from_slice(b"ee1:t4:");
    r.extend_from_slice(&tx);
    r.extend_from_slice(b"1:y1:re");
    r
}

#[test]
fn bep32_mixed_peers_checked_nodes_and_transaction() {
    let tx = [9; 4];
    let data = dht_answer(tx);
    let reply = dht::parse(&data, tx, true).unwrap();
    let v6 = V6.parse::<SocketAddr>().unwrap();
    assert_eq!(reply.nodes, [([6; 20], v6)]);
    assert_eq!(reply.peers, [V4.parse().unwrap(), v6]);
    assert!(dht::parse(&data, tx, false).unwrap().peers.is_empty());
    assert!(dht::parse(&data, [8; 4], true).is_none());
    assert!(dht::parse(&data[..data.len() - 1], tx, true).is_none());
    assert!(
        dht::parse(
            b"d1:rd2:id20:abcdefghijklmnopqrst6:nodes61:xe1:t4:abcd1:y1:re",
            *b"abcd",
            true
        )
        .is_none()
    );
    assert!(
        dht::parse(
            b"d1:rd2:id20:abcdefghijklmnopqrste1:t4:abcd1:t4:abcd1:y1:re",
            *b"abcd",
            true
        )
        .is_none()
    );
    let mut oversized = data;
    oversized.resize(2049, 0);
    assert!(dht::parse(&oversized, tx, true).is_none());
}

async fn loopback_pair() -> (UdpSocket, UdpSocket) {
    let a = UdpSocket::bind((Ipv6Addr::LOCALHOST, 0)).await.unwrap();
    let b = UdpSocket::bind((Ipv6Addr::LOCALHOST, 0)).await.unwrap();
    a.connect(b.local_addr().unwrap()).await.unwrap();
    b.connect(a.local_addr().unwrap()).await.unwrap();
    (a, b)
}

#[tokio::test]
async fn read_only_dht_over_loopback_does_not_send_hash_to_bootstrap() {
    let (client, node) = loopback_pair().await;
    let hash = Id20::new([42; 20]);
    for wire in [None, Some(hash)] {
        let server = async {
            let mut buf = [0; 1024];
            let n = node.recv(&mut buf).await.unwrap();
            let BencodeValue::Dict(msg) = dyn_from_bytes::<ByteBuf>(&buf[..n]).unwrap() else {
                panic!()
            };
            assert_eq!(msg[&ByteBuf(b"ro")], BencodeValue::Integer(1));
            let BencodeValue::Dict(args) = &msg[&ByteBuf(b"a")] else {
                panic!()
            };
            assert_eq!(
                args[&ByteBuf(b"want")],
                BencodeValue::List(vec![BencodeValue::Bytes(ByteBuf(b"n6"))])
            );
            assert_eq!(args.contains_key(&ByteBuf(b"info_hash")), wire.is_some());
            assert_eq!(args.contains_key(&ByteBuf(b"target")), wire.is_none());
            assert_eq!(buf[..n].windows(20).any(|s| s == hash.0), wire.is_some());
            let BencodeValue::Bytes(tx) = &msg[&ByteBuf(b"t")] else {
                panic!()
            };
            node.send(&dht_answer(tx.0.try_into().unwrap()))
                .await
                .unwrap();
        };
        let (answer, ()) = timeout(Duration::from_secs(2), async {
            tokio::join!(dht::query(&client, [7; 20], wire), server)
        })
        .await
        .unwrap();
        let answer = answer.unwrap();
        assert_eq!(answer.nodes.len(), 1);
        assert_eq!(answer.peers.len(), if wire.is_some() { 2 } else { 0 });
    }
}

#[test]
fn tracker_is_exact_allowlist_only() {
    let approved = crate::TRACKERS[0].to_string();
    assert!(tracker::approved(&[]).is_empty());
    assert_eq!(
        tracker::approved(&[
            "udp://invalid.invalid:80/announce".to_owned(),
            format!("{approved}?extra=1"),
            approved.clone(),
            approved,
        ])
        .len(),
        1
    );
}

#[tokio::test]
async fn udp6_tracker_checks_both_transactions_and_18_byte_records() {
    let (client, tracker_socket) = loopback_pair().await;
    let wire = Id20::new([8; 20]);
    for valid in [false, true] {
        let server = async {
            let mut buf = [0; 128];
            assert_eq!(tracker_socket.recv(&mut buf).await.unwrap(), 16);
            assert_eq!(buf[..8], 0x41727101980u64.to_be_bytes());
            let mut connect_reply = [0; 16];
            connect_reply[4..8].copy_from_slice(&buf[12..16]);
            connect_reply[8..].fill(9);
            if !valid {
                connect_reply[4] ^= 1;
            }
            tracker_socket.send(&connect_reply).await.unwrap();
            if !valid {
                return;
            }
            assert_eq!(tracker_socket.recv(&mut buf).await.unwrap(), 98);
            assert_eq!(buf[..8], [9; 8]);
            assert_eq!(buf[8..12], 1u32.to_be_bytes());
            assert_eq!(buf[16..36], wire.0);
            assert_eq!(buf[84..88], [0; 4]);
            assert_eq!(buf[96..98], [0; 2]);
            let mut reply = vec![0; 20];
            reply[..8].copy_from_slice(&buf[8..16]);
            reply.extend(record("[::1]:80"));
            reply.extend(record(V6));
            let tx: [u8; 4] = buf[12..16].try_into().unwrap();
            let mut bad = tx;
            bad[0] ^= 1;
            assert!(tracker::parse(&reply, bad).is_none());
            assert!(tracker::parse(&reply[1..], tx).is_none());
            tracker_socket.send(&reply).await.unwrap();
        };
        let (answer, ()) = timeout(Duration::from_secs(2), async {
            tokio::join!(tracker::exchange(&client, wire), server)
        })
        .await
        .unwrap();
        if valid {
            assert_eq!(answer.unwrap(), [V6.parse::<SocketAddr>().unwrap()]);
        } else {
            assert!(answer.is_none());
        }
    }
}

#[tokio::test]
async fn missing_route_never_polls_sources_and_cancel_wakes_pending_lookup() {
    let never = stream::poll_fn(|_| panic!("no IPv6 route must skip all DNS and sockets"));
    let stop = CancellationToken::new();
    let mut no_route = bounded(never.boxed(), stop.clone(), || false);
    assert!(no_route.next().await.is_none());
    let slow = bounded(stream::pending().boxed(), stop.clone(), || true);
    let v4 = V4.parse::<SocketAddr>().unwrap();
    let mut combined = stream::select(slow, stream::iter([v4]));
    assert_eq!(combined.next().await, Some(v4));
    let cancel = async {
        tokio::task::yield_now().await;
        stop.cancel();
    };
    let (next, ()) = timeout(Duration::from_secs(1), async {
        tokio::join!(combined.next(), cancel)
    })
    .await
    .unwrap();
    assert!(next.is_none());
    assert!(
        discover(Id20::new([5; 20]), &[], stop)
            .next()
            .await
            .is_none()
    );
}

#[tokio::test]
async fn emitted_peer_set_is_unique_and_capped() {
    let v6 = V6.parse::<SocketAddr>().unwrap();
    let peers = (1..=512).flat_map(move |port| [SocketAddr::new(v6.ip(), port); 2]);
    let result = bounded(
        stream::iter(peers).boxed(),
        CancellationToken::new(),
        || true,
    )
    .collect::<Vec<_>>()
    .await;
    assert_eq!(result.len(), MAX_PEERS);
    assert_eq!(result.last().unwrap().port(), MAX_PEERS as u16);
}

#[tokio::test]
async fn dht_walk_prioritizes_nearest_limits_parallelism_and_recovers_from_timeouts() {
    use futures_util::{FutureExt, stream::FuturesUnordered};
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering::Relaxed},
    };

    let mut root = dht::Reply::default();
    // Each pair of candidates shares a /64, but has different host bits.
    for n in 1..=32u8 {
        for host in [1, 2] {
            let ip = Ipv6Addr::new(0x2606, 0x4700, 1, n.into(), 0, 0, 0, host);
            root.nodes.push(([n; 20], SocketAddr::from((ip, 6881))));
        }
    }
    let active = FuturesUnordered::new();
    active.push(std::future::ready(Some(root)).boxed());
    let mut visited = Vec::new();
    let pending = Arc::new(AtomicUsize::new(0));
    let mut peak = 0;
    // A high target ID forces the walk to prefer the last records, not
    // the first entries in the response or the lowest numeric node ID.
    let found = dht::walk(Id20::new([255; 20]), active, |addr| {
        let SocketAddr::V6(v6) = addr else { panic!() };
        let n = v6.ip().segments()[3];
        visited.push(n);
        peak = peak.max(pending.fetch_add(1, Relaxed) + 1);
        let pending = pending.clone();
        async move {
            tokio::task::yield_now().await;
            pending.fetch_sub(1, Relaxed);
            // All four first queries fail. A later path yields a peer.
            (n == 28).then(|| dht::Reply {
                peers: vec![V6.parse().unwrap()],
                ..Default::default()
            })
        }
        .boxed()
    })
    .collect::<Vec<_>>()
    .await;
    assert_eq!(found, [V6.parse::<SocketAddr>().unwrap()]);
    assert_eq!(peak, 4);
    assert_eq!(pending.load(Relaxed), 0);
    assert_eq!(visited, (9..=32u16).rev().collect::<Vec<_>>());
}

#[test]
fn ip_filter_is_independent_of_port_and_scope() {
    let allowed: fn(IpAddr) -> bool = public_ip;
    for text in [V4, V6, "[2606:4700::1%2]:80"] {
        let mut addr = text.parse::<SocketAddr>().unwrap();
        assert!(allowed(addr.ip()));
        addr.set_port(0);
        assert!(!public_peer(addr));
    }
    for text in [
        "127.0.0.1",
        "192.88.99.2",
        "::1",
        "::ffff:8.8.8.8",
        "fe80::1",
    ] {
        assert!(!allowed(text.parse().unwrap()));
    }
}
