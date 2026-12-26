//! Loopback only. Never bootstrap DHT, query trackers or bind public interfaces.
use super::StreamConnector;
use crate::PeerQuota;
use librqbit_utp::{SocketOpts, UtpSocketUdp};
use std::{
    net::{Ipv4Addr, Ipv6Addr, SocketAddr},
    num::NonZeroUsize,
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, UdpSocket},
    time::timeout,
};

const DEADLINE: Duration = Duration::from_secs(6);
const LOCAL: (Ipv4Addr, u16) = (Ipv4Addr::LOCALHOST, 0);

#[tokio::test]
async fn tcp_wins_without_binding_udp_and_charges_quota_once() {
    for metered in [false, true] {
        let listener = TcpListener::bind(LOCAL).await.unwrap();
        let quota = metered.then(|| Arc::new(PeerQuota::new(4)));
        let client = StreamConnector {
            quota: quota.clone(),
            ..Default::default()
        };
        let addr = listener.local_addr().unwrap();
        timeout(DEADLINE, async {
            let (mut reader, mut writer, utp) = client.connect(addr).await.unwrap();
            assert!(!utp);
            assert!(!client.utp.initialized());
            let (mut peer, _) = listener.accept().await.unwrap();
            writer.write_all(b"x").await.unwrap();
            assert_eq!(peer.read_u8().await.unwrap(), b'x');
            peer.write_all(b"12345").await.unwrap();
            let mut buf = [0u8; 5];
            if let Some(quota) = quota {
                reader.read_exact(&mut buf[..4]).await.unwrap();
                assert_eq!(quota.received(), 4);
                assert_eq!(quota.sent(), 1);
                assert!(reader.read_u8().await.is_err());
                assert!(client.connect(addr).await.is_err());
            } else {
                reader.read_exact(&mut buf).await.unwrap();
                assert_eq!(&buf, b"12345");
            }
        })
        .await
        .unwrap();
    }
}

async fn echo_over_utp(local: SocketAddr) {
    let opts = SocketOpts {
        max_live_vsocks: NonZeroUsize::new(2),
        ..Default::default()
    };
    let stop = opts.cancellation_token.clone().drop_guard();
    let server = UtpSocketUdp::new_udp_with_opts(local, opts).await.unwrap();
    let client = StreamConnector::default();
    let addr = server.bind_addr();
    assert!(addr.ip().is_loopback());
    let payload: Vec<_> = (0..96 * 1024).map(|n| (n % 251) as u8).collect();
    let serve = async {
        let mut stream = server.accept().await.unwrap();
        assert!(stream.remote_addr().ip().is_loopback());
        assert_eq!(stream.read_u8().await.unwrap(), b'x');
        stream.write_all(&payload).await.unwrap();
        assert_eq!(stream.read_u8().await.unwrap(), b'y');
        stream.remote_addr()
    };
    let receive = async {
        let (mut r, mut w, utp) = client.connect(addr).await.unwrap();
        assert!(utp);
        w.write_all(b"x").await.unwrap();
        let mut bytes = vec![0u8; payload.len()];
        r.read_exact(&mut bytes).await.unwrap();
        assert_eq!(bytes, payload);
        w.write_all(b"y").await.unwrap();
        w.flush().await.unwrap();
    };
    let (remote, ()) = timeout(DEADLINE, async { tokio::join!(serve, receive) })
        .await
        .unwrap();
    client.stop.cancel();
    drop(stop);
    assert_released(remote).await;
}

async fn assert_released(addr: SocketAddr) {
    assert!(addr.ip().is_loopback());
    timeout(Duration::from_secs(2), async {
        loop {
            match UdpSocket::bind(addr).await {
                Ok(_) => break,
                Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                Err(e) => panic!("loopback rebind failed: {e}"),
            }
        }
    })
    .await
    .expect("uTP socket not released");
}

#[tokio::test]
async fn upstream_utp_only_peer_and_session_cancellation() {
    echo_over_utp(LOCAL.into()).await;
}

#[tokio::test]
async fn ipv6_loopback_utp_only_peer() {
    let addr = SocketAddr::from((Ipv6Addr::LOCALHOST, 0));
    if UdpSocket::bind(addr).await.is_ok() {
        echo_over_utp(addr).await;
    }
}

#[test]
fn loopback_policy_intersects_with_the_peer_filter_before_dialing() {
    let mut client = StreamConnector {
        loopback_only: true,
        peer_allowed: Some(|_| true),
        ..Default::default()
    };
    let v4 = (Ipv4Addr::LOCALHOST, 1).into();
    let v6 = (Ipv6Addr::LOCALHOST, 1).into();
    assert!(client.utp_available(v4));
    assert!(client.utp_available(v6));
    assert!(!client.allowed((Ipv4Addr::new(192, 0, 2, 1), 1).into()));
    assert!(!client.allowed("[2001:db8::1]:1".parse().unwrap()));
    client.peer_allowed = Some(|ip| ip.is_ipv4());
    assert!(client.allowed(v4));
    assert!(!client.utp_available(v6));
    assert!(!client.utp.initialized());
}

fn punch_client() -> StreamConnector {
    StreamConnector {
        enable_holepunch: true,
        loopback_only: true,
        peer_allowed: Some(|ip| ip.is_loopback()),
        ..Default::default()
    }
}

#[tokio::test]
async fn rendezvous_matches_both_directions_on_the_same_sockets() {
    let a = punch_client();
    let b = punch_client();
    let a_addr = a.utp.local_addr(&a.stop).await;
    let b_addr = b.utp.local_addr(&b.stop).await;
    timeout(DEADLINE, async {
        for reverse in [false, true] {
            let (a_stream, b_stream) = tokio::join!(
                a.connect_utp(b_addr, reverse),
                b.connect_utp(a_addr, !reverse),
            );
            let (mut ar, mut aw, au) = a_stream.unwrap();
            let (mut br, mut bw, bu) = b_stream.unwrap();
            assert!(au && bu);
            aw.write_all(b"a").await.unwrap();
            bw.write_all(b"b").await.unwrap();
            assert_eq!(ar.read_u8().await.unwrap(), b'b');
            assert_eq!(br.read_u8().await.unwrap(), b'a');
        }
    })
    .await
    .unwrap();
    drop((a, b));
    assert_released(a_addr).await;
    assert_released(b_addr).await;
}

#[tokio::test]
async fn pending_dial_only_accepts_requested_endpoint_and_cancels_promptly() {
    let client = punch_client();
    let target = UdpSocket::bind(LOCAL).await.unwrap();
    let other = UdpSocket::bind(LOCAL).await.unwrap();
    let addr = target.local_addr().unwrap();
    let local = client.utp.local_addr(&client.stop).await;
    let dial = client.connect_utp(addr, false);
    let observe = async {
        let mut buf = [0u8; 2048];
        let (n, from) = target.recv_from(&mut buf).await.unwrap();
        assert_eq!(from, local);
        assert_eq!(buf[0], 0x41);
        other.send_to(&buf[..n], local).await.unwrap();
        assert!(
            timeout(Duration::from_millis(100), other.recv_from(&mut buf))
                .await
                .is_err()
        );
        assert!(client.connect_utp(addr, true).await.is_err());
        client.stop.cancel();
    };
    let (result, ()) = timeout(Duration::from_secs(1), async {
        tokio::join!(dial, observe)
    })
    .await
    .unwrap();
    assert!(result.is_err());
    assert_released(local).await;
}

#[tokio::test]
async fn timeout_removes_the_registration_before_retry() {
    let client = punch_client();
    let target = UdpSocket::bind(LOCAL).await.unwrap();
    let addr = target.local_addr().unwrap();
    let error = timeout(DEADLINE, client.connect_utp(addr, false))
        .await
        .expect("dial did not respect its own deadline")
        .err()
        .expect("a silent peer cannot complete the handshake");
    assert!(error.is::<tokio::time::error::Elapsed>());
    let mut buf = [0u8; 128];
    let retry = async {
        let (_, first) = target.recv_from(&mut buf).await.unwrap();
        let observe = async {
            let (_, second) = target.recv_from(&mut buf).await.unwrap();
            assert_eq!(first, second);
            client.stop.cancel();
        };
        let (result, ()) = tokio::join!(client.connect_utp(addr, false), observe);
        assert!(result.is_err());
    };
    timeout(Duration::from_secs(1), retry).await.unwrap();
}

#[tokio::test]
async fn cancellation_closes_an_active_stream_with_live_halves() {
    let a = punch_client();
    let b = punch_client();
    let a_addr = a.utp.local_addr(&a.stop).await;
    let b_addr = b.utp.local_addr(&b.stop).await;
    timeout(DEADLINE, async {
        let (a_stream, b_stream) =
            tokio::join!(a.connect_utp(b_addr, false), b.connect_utp(a_addr, true),);
        let (mut reader, mut writer, _) = a_stream.unwrap();
        let (mut peer_reader, mut peer_writer, _) = b_stream.unwrap();
        // A uTP SYN has zero receive window. As in an outgoing BT handshake,
        // the initiator sends data before the responder can reply.
        writer.write_all(b"x").await.unwrap();
        assert_eq!(peer_reader.read_u8().await.unwrap(), b'x');
        peer_writer.write_all(b"a").await.unwrap();
        assert_eq!(reader.read_u8().await.unwrap(), b'a');
        let cancel = async {
            tokio::time::sleep(Duration::from_millis(20)).await;
            a.stop.cancel();
        };
        let (read, ()) = timeout(Duration::from_secs(1), async {
            tokio::join!(reader.read_u8(), cancel)
        })
        .await
        .unwrap();
        assert!(read.is_err());
        assert_released(a_addr).await;
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn no_utp_for_proxy_probes_disabled_punch_or_filtered_addresses() {
    let peer = UdpSocket::bind(LOCAL).await.unwrap();
    let addr = peer.local_addr().unwrap();
    let probe = StreamConnector {
        quota: Some(Arc::new(PeerQuota::new(8))),
        ..punch_client()
    };
    let proxy = StreamConnector {
        proxy_config: Some(super::SocksProxyConfig {
            host: Ipv4Addr::LOCALHOST.to_string(),
            port: addr.port(),
            username_password: None,
        }),
        ..punch_client()
    };
    let denied = StreamConnector {
        peer_allowed: Some(|_| false),
        ..punch_client()
    };
    for client in [probe, proxy, denied] {
        assert!(!client.utp_available(addr));
        assert!(client.connect_utp(addr, true).await.is_err());
        assert!(timeout(DEADLINE, client.connect(addr))
            .await
            .unwrap()
            .is_err());
        assert!(!client.utp.initialized());
    }
    let client = StreamConnector::default();
    assert!(client.connect_utp(addr, true).await.is_err());
    assert!(!client.utp_available((Ipv4Addr::LOCALHOST.to_ipv6_mapped(), 1).into()));
    assert!(!client.utp.initialized());
}
