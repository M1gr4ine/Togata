//! End-to-end listener checks using only loopback peers and no trackers or DHT.
use crate::{HandshakeStats, PeerQuota, Session, SessionOptions};
use std::{net::Ipv4Addr, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    time::timeout,
};

fn options() -> SessionOptions {
    SessionOptions {
        disable_dht: true,
        listen_loopback_only: true,
        listen_port_range: Some(0..1),
        enable_upnp_port_forwarding: true,
        default_gateway: Some(|| panic!("offline sessions must never discover a gateway")),
        ..Default::default()
    }
}

#[tokio::test]
async fn tcp_listener_does_not_outlive_a_dropped_session() -> anyhow::Result<()> {
    let stats = Arc::new(HandshakeStats::default());
    let opts = SessionOptions {
        handshake_stats: stats.clone(),
        ..options()
    };
    let session = Session::new_with_opts(Default::default(), opts).await?;
    let stop = session.cancellation_token().clone();
    assert_eq!(session.port_mapping_status(), "off");
    assert!(matches!(session.inbound_status(), "dual" | "ipv4"));
    let addr = (Ipv4Addr::LOCALHOST, session.tcp_listen_port().unwrap());
    let mut pending = TcpStream::connect(addr).await?;
    timeout(Duration::from_secs(2), async {
        while stats.video().tcp_connections == 0 {
            tokio::task::yield_now().await;
        }
    })
    .await?;
    drop(session);
    timeout(Duration::from_secs(2), stop.cancelled()).await?;
    assert!(timeout(Duration::from_secs(2), pending.read_u8())
        .await?
        .is_err());
    Ok(())
}

#[tokio::test]
async fn incoming_ip_filter_runs_before_handshake() -> anyhow::Result<()> {
    let stats = Arc::new(HandshakeStats::default());
    let opts = SessionOptions {
        peer_allowed: Some(|_| false),
        enable_holepunch: true,
        handshake_stats: stats.clone(),
        ..options()
    };
    let session = Session::new_with_opts(Default::default(), opts).await?;
    let addr = (Ipv4Addr::LOCALHOST, session.tcp_listen_port().unwrap());
    let mut blocked = TcpStream::connect(addr).await?;
    assert!(timeout(Duration::from_secs(2), blocked.read_u8())
        .await?
        .is_err());
    assert_eq!(stats.video().tcp_connections, 0);
    session.cancellation_token().cancel();
    assert_eq!(session.tcp_listen_port(), None);
    assert_eq!(session.inbound_status(), "off");
    Ok(())
}

#[tokio::test]
async fn loopback_fixture_keeps_the_shared_wire_quota() -> anyhow::Result<()> {
    let quota = Arc::new(PeerQuota::new(9));
    let opts = SessionOptions {
        peer_quota: Some(quota.clone()),
        enable_holepunch: true,
        ..options()
    };
    let session = Session::new_with_opts(Default::default(), opts).await?;
    let addr = (Ipv4Addr::LOCALHOST, session.tcp_listen_port().unwrap());
    let mut peer = TcpStream::connect(addr).await?;
    peer.write_all(b"\x13BitTorrent protocol").await?;
    timeout(
        Duration::from_secs(2),
        session.cancellation_token().cancelled(),
    )
    .await?;
    assert_eq!(quota.received(), 9);
    assert_eq!(session.tcp_listen_port(), None);
    assert_eq!(session.port_mapping_status(), "off");
    Ok(())
}
