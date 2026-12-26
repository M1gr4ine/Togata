//! Public session API with synthetic loopback peers. The test's address
//! policy replaces the core's public-only predicate. DHT and trackers are off.
use crate::{
    AddTorrent, AddTorrentOptions, PeerConnectionOptions, PeerQuota, Session, SessionOptions,
};
use anyhow::{ensure, Context, Result};
use std::{net::SocketAddr, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
    time::timeout,
};

const DEADLINE: Duration = Duration::from_secs(6);

async fn client(
    dir: &tempfile::TempDir,
    peers: &[SocketAddr],
    enabled: bool,
    probe: bool,
    listen: bool,
) -> Result<Arc<Session>> {
    let session = Session::new_with_opts(
        dir.path().into(),
        SessionOptions {
            disable_dht: true,
            disable_dht_persistence: true,
            listen_port_range: listen.then_some(0..1),
            listen_loopback_only: true,
            enable_holepunch: enabled,
            peer_opts: Some(PeerConnectionOptions {
                connect_timeout: Some(Duration::from_millis(1200)),
                ..Default::default()
            }),
            peer_allowed: Some(|ip| ip.is_loopback()),
            peer_quota: probe.then(|| Arc::new(PeerQuota::new(65536))),
            ..Default::default()
        },
    )
    .await?;
    let torrent = b"d4:infod6:lengthi16384e4:name5:x.bin12:piece lengthi16384e6:pieces20:xxxxxxxxxxxxxxxxxxxxee";
    session
        .add_torrent(
            AddTorrent::from_bytes(torrent.to_vec()),
            Some(AddTorrentOptions {
                initial_peers: Some(peers.to_vec()),
                disable_trackers: true,
                ..Default::default()
            }),
        )
        .await?
        .into_handle()
        .context("missing test torrent")?
        .wait_until_initialized()
        .await?;
    Ok(session)
}

async fn extension(socket: &mut TcpStream) -> Result<Vec<u8>> {
    loop {
        let len = socket.read_u32().await? as usize;
        ensure!(len <= 4096);
        let mut bytes = vec![0; len];
        socket.read_exact(&mut bytes).await?;
        if bytes.first() == Some(&20) {
            return Ok(bytes);
        }
    }
}

async fn handshake(
    listener: &TcpListener,
    remote: u8,
    enabled: bool,
    port: Option<u16>,
) -> Result<TcpStream> {
    let (mut socket, from) = listener.accept().await?;
    ensure!(from.ip().is_loopback());
    let mut hello = [0; 68];
    socket.read_exact(&mut hello).await?;
    hello[48..].fill(remote);
    socket.write_all(&hello).await?;
    let frame = extension(&mut socket).await?;
    let key = b"12:ut_holepunchi4e";
    ensure!(frame.windows(key.len()).any(|s| s == key) == enabled);
    if let Some(port) = port {
        let key = format!("1:pi{port}e");
        ensure!(frame.windows(key.len()).any(|s| s == key.as_bytes()));
    } else {
        ensure!(!frame.windows(4).any(|s| s == b"1:pi"));
    }
    let hello = format!("\x14\0d1:md12:ut_holepunchi{remote}eee");
    socket.write_u32(hello.len() as u32).await?;
    socket.write_all(hello.as_bytes()).await?;
    Ok(socket)
}

fn wire(id: u8, kind: u8, addr: SocketAddr, error: u8) -> Vec<u8> {
    let SocketAddr::V4(addr) = addr else {
        unreachable!()
    };
    let mut bytes = vec![20, id, kind, 0];
    bytes.extend(addr.ip().octets());
    bytes.extend(addr.port().to_be_bytes());
    bytes.extend([0, 0, 0, error]);
    bytes
}

async fn send(socket: &mut TcpStream, bytes: &[u8]) -> Result<()> {
    socket.write_u32(bytes.len() as u32).await?;
    socket.write_all(bytes).await?;
    Ok(())
}

#[tokio::test]
async fn no_advertisement_when_disabled_or_probing() -> Result<()> {
    for (enabled, probe, listen) in [
        (false, false, false),
        (false, false, true),
        (true, true, false),
    ] {
        timeout(DEADLINE, async {
            let dir = tempfile::tempdir()?;
            let listener = TcpListener::bind(("127.0.0.1", 0)).await?;
            let session = client(&dir, &[listener.local_addr()?], enabled, probe, listen).await?;
            let port = session.tcp_listen_port();
            ensure!(port.is_some() == listen);
            let _peer = handshake(&listener, 18, false, port).await?;
            session.cancellation_token().cancel();
            ensure!(session.tcp_listen_port().is_none());
            Ok::<_, anyhow::Error>(())
        })
        .await??;
    }
    Ok(())
}

#[tokio::test]
async fn relay_negotiates_each_direction_and_ignores_unknown_connect_targets() -> Result<()> {
    timeout(DEADLINE, async {
        let dir = tempfile::tempdir()?;
        let first = TcpListener::bind(("127.0.0.1", 0)).await?;
        let second = TcpListener::bind(("127.0.0.2", 0)).await?;
        let a = first.local_addr()?;
        let b = second.local_addr()?;
        let session = client(&dir, &[a, b], true, false, false).await?;
        let mut one = handshake(&first, 17, true, None).await?;
        let mut two = handshake(&second, 29, true, None).await?;
        // Use an error round trip to ensure the second mapping is live.
        let missing = SocketAddr::from(([127, 0, 0, 4], 6881));
        send(&mut two, &wire(4, 0, missing, 0)).await?;
        ensure!(extension(&mut two).await? == wire(29, 2, missing, 2));
        let unknown = UdpSocket::bind(("127.0.0.3", 0)).await?;
        send(&mut one, &wire(4, 1, unknown.local_addr()?, 0)).await?;
        send(&mut one, &wire(4, 0, b, 0)).await?;
        ensure!(extension(&mut one).await? == wire(17, 1, b, 0));
        ensure!(extension(&mut two).await? == wire(29, 1, a, 0));
        // The peer can update its BEP 10 ID, or set it to zero to withdraw.
        send(&mut one, b"\x14\0d1:md12:ut_holepunchi31eee").await?;
        send(&mut one, &wire(4, 0, a, 0)).await?;
        ensure!(extension(&mut one).await? == wire(31, 2, a, 4));
        send(&mut one, b"\x14\0d1:md12:ut_holepunchi0eee").await?;
        send(&mut one, &wire(4, 0, unknown.local_addr()?, 0)).await?;
        ensure!(timeout(Duration::from_millis(120), extension(&mut one))
            .await
            .is_err());
        ensure!(
            timeout(Duration::from_millis(500), unknown.recv(&mut [0; 128]))
                .await
                .is_err()
        );
        session.cancellation_token().cancel();
        Ok::<_, anyhow::Error>(())
    })
    .await?
}

#[tokio::test]
async fn failed_known_peer_uses_the_same_udp_socket_and_rechecks_torrent_identity() -> Result<()> {
    rendezvous(true).await?;
    rendezvous(false).await
}

fn pex_target(addr: SocketAddr) -> Vec<u8> {
    let SocketAddr::V4(addr) = addr else {
        unreachable!()
    };
    let mut pex = b"\x14\x01d5:added6:".to_vec();
    pex.extend(addr.ip().octets());
    pex.extend(addr.port().to_be_bytes());
    pex.extend(b"7:added.f1:\x08e");
    pex
}

#[tokio::test]
async fn pex_alone_cannot_authorize_rendezvous() -> Result<()> {
    timeout(DEADLINE, async {
        let dir = tempfile::tempdir()?;
        let relay = TcpListener::bind(("127.0.0.1", 0)).await?;
        let target = UdpSocket::bind(("127.0.0.2", 0)).await?;
        let session = client(&dir, &[relay.local_addr()?], true, false, false).await?;
        let mut socket = handshake(&relay, 21, true, None).await?;
        send(&mut socket, &pex_target(target.local_addr()?)).await?;
        // PEX may still trigger normal BT discovery. After the ordinary
        // dial times out, no BEP 55 request may be sent to the relay.
        target.recv_from(&mut [0; 1500]).await?;
        ensure!(timeout(Duration::from_secs(2), extension(&mut socket))
            .await
            .is_err());
        session.cancellation_token().cancel();
        Ok::<_, anyhow::Error>(())
    })
    .await?
}

async fn rendezvous(correct_torrent: bool) -> Result<()> {
    use librqbit_utp::{SocketOpts, UtpSocketUdp};
    timeout(DEADLINE, async {
        let dir = tempfile::tempdir()?;
        let relay = TcpListener::bind(("127.0.0.1", 0)).await?;
        let silent = UdpSocket::bind(("127.0.0.2", 0)).await?;
        let addr = silent.local_addr()?;
        let session = client(&dir, &[relay.local_addr()?, addr], true, false, false).await?;
        let mut socket = handshake(&relay, 19, true, None).await?;
        send(&mut socket, &pex_target(addr)).await?;
        let (_, source) = silent.recv_from(&mut [0; 1500]).await?;
        ensure!(source.ip().is_loopback());
        ensure!(extension(&mut socket).await? == wire(19, 0, addr, 0));
        drop(silent);
        let opts = SocketOpts::default();
        let _guard = opts.cancellation_token.clone().drop_guard();
        let server = UtpSocketUdp::new_udp_with_opts(addr, opts).await?;
        send(&mut socket, &wire(4, 1, addr, 0)).await?;
        let mut peer = server.accept().await?;
        ensure!(peer.remote_addr() == source);
        let mut hello = [0; 68];
        peer.read_exact(&mut hello).await?;
        ensure!(&hello[..20] == b"\x13BitTorrent protocol");
        if !correct_torrent {
            hello[28] ^= 1;
        }
        hello[48..].fill(99);
        peer.write_all(&hello).await?;
        peer.flush().await?;
        if correct_torrent {
            let len = peer.read_u32().await?;
            ensure!((2..4096).contains(&len));
            ensure!(peer.read_u16().await? == 0x1400);
        } else {
            // A mismatched torrent must never receive an extended handshake.
            ensure!(peer.read_u8().await.is_err());
        }
        session.cancellation_token().cancel();
        Ok::<_, anyhow::Error>(())
    })
    .await?
}
