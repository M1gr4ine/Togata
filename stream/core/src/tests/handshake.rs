use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use librqbit::PeerConnectionOptions;
use tokio::{net::TcpStream, time::sleep};

pub(super) async fn accept(listener: &TcpListener) -> Result<(TcpStream, [u8; 68])> {
    let (mut socket, address) = listener.accept().await?;
    ensure!(address.ip().is_loopback());
    socket.set_nodelay(true)?;
    let mut frame = [0; 68];
    socket.read_exact(&mut frame).await?;
    ensure!(&frame[..20] == b"\x13BitTorrent protocol");
    frame[48..].copy_from_slice(b"-TG0001-123456789012");
    Ok((socket, frame))
}

async fn fixture(valid: bool) -> Result<(Vec<u8>, Vec<u8>, Id20)> {
    let seed = tempfile::tempdir()?;
    let path = seed.path().join("fixture.mp4");
    let mut data = vec![37; 16384];
    if valid {
        data[..16].copy_from_slice(b"\0\0\0\x10ftypisom\0\0\0\0");
    }
    std::fs::write(&path, &data)?;
    let torrent = create_torrent(
        &path,
        CreateTorrentOptions {
            piece_length: Some(32768),
            ..Default::default()
        },
    ).await?;
    Ok((data, torrent.as_bytes()?.to_vec(), torrent.info_hash()))
}

async fn serve_piece(listener: TcpListener, data: &[u8], split: usize) -> Result<()> {
    let (mut socket, mut frame) = accept(&listener).await?;
    frame[20..28].fill(0);
    if split != 0 {
        socket.write_all(&frame[..split]).await?;
        // A parser accepting the prefix or closing early fails this check.
        ensure!(timeout(Duration::from_millis(50), socket.read_u8()).await.is_err());
    }
    // Coalesce the end of the handshake, bitfield and unchoke.
    let mut tail = frame[split..].to_vec();
    tail.extend([0, 0, 0, 2, 5, 0x80, 0, 0, 0, 1, 1]);
    socket.write_all(&tail).await?;
    loop {
        let len = socket.read_u32().await? as usize;
        ensure!((1..=64).contains(&len));
        let mut msg = vec![0; len];
        socket.read_exact(&mut msg).await?;
        if msg[0] == 6 {
            ensure!(len == 13 && msg[1..9] == [0; 8]);
            ensure!(msg[9..] == (data.len() as u32).to_be_bytes());
            socket.write_u32(data.len() as u32 + 9).await?;
            socket.write_u8(7).await?;
            socket.write_all(&msg[1..9]).await?;
            socket.write_all(data).await?;
            return Ok(());
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fragmented_and_coalesced_frames_release_only_a_matching_header() -> Result<()> {
    for (split, valid) in [(1, true), (48, true), (67, true), (0, true), (0, false)] {
        let (data, torrent, hash) = fixture(valid).await?;
        let cache = tempfile::tempdir()?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let open = ffi(json!({
            "op":"btOpen", "input":Magnet::from_id20(hash, vec![], None).to_string(),
            "metadata":STANDARD.encode(torrent), "folder":cache.path(), "peer":listener.local_addr()?
        }));
        let id = &open["stream"];
        ensure!(id.is_string());
        let result = timeout(Duration::from_secs(5), async {
            serve_piece(listener, &data, split).await?;
            loop {
                let state = ffi(json!({"op":"btStats","stream":id}));
                if state["url"].is_string() || state["failure"].is_string() {
                    if let Some(url) = state["url"].as_str() {
                        let (_, bytes) = range(url, "0-8191").await?;
                        ensure!(bytes == data[..8192]);
                        // Keep a player GET pending. The optional decoder must not
                        // consume or replace its seek ticket, even on a failed GET.
                        let owner = OPEN.lock().unwrap()[id.as_str().unwrap()].clone();
                        let body = owner.begin_body();
                        let pending = owner.begin_read(&body).unwrap();
                        let audio = state["audioUrl"].as_str().context("missing cache URL")?;
                        ensure!(audio.contains("/speech.") && audio != url);
                        let (reply, bytes) = range(audio, "1-5000").await?;
                        ensure!(reply.starts_with("HTTP/1.1 206") && bytes == data[1..=5000]);
                        let (reply, _) = range(&format!("{audio}?x"), "0-1").await?;
                        ensure!(reply.starts_with("HTTP/1.1 404"));
                        let (reply, _) = range(&audio.replace("/speech.", "/video."), "0-1").await?;
                        ensure!(reply.starts_with("HTTP/1.1 404"));
                        ensure!(!body.is_cancelled());
                        ensure!(ffi(json!({"op":"btSeekArm","stream":id}))["ticket"] == pending.ticket);
                    }
                    break Ok::<_, anyhow::Error>(state);
                }
                sleep(Duration::from_millis(10)).await;
            }
        }).await;
        ffi(json!({"op":"btClose","stream":id}));
        let state = result??;
        assert_eq!(state["tcpConnections"], 1);
        assert_eq!(state["handshakes"], 1);
        assert_eq!(state["metadataStats"]["handshakes"], 0);
        assert_eq!(state["negotiationAttempts"], 0);
        assert_eq!(state["verifiedPieces"], 1);
        assert_eq!(state["received"], data.len());
        assert_eq!(state["headerReady"], valid);
        assert_eq!(state["url"].is_string(), valid);
        assert_eq!(state["failure"].is_string(), !valid);
        if !valid {
            assert_eq!(state["peers"], 0);
            assert_eq!(state["connecting"], 0);
        }
    }
    Ok(())
}

#[tokio::test]
async fn metadata_handshake_only_never_counts_as_video() -> Result<()> {
    let cache = tempfile::tempdir()?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let open = ffi(json!({
        "op":"btOpen", "input":format!("magnet:?xt=urn:btih:{}", "1".repeat(40)),
        "folder":cache.path(), "peer":listener.local_addr()?
    }));
    let id = &open["stream"];
    let result = timeout(Duration::from_secs(4), async {
        let (mut socket, frame) = accept(&listener).await?;
        socket.write_all(&frame).await?;
        socket.shutdown().await?;
        loop {
            let stats = ffi(json!({"op":"btStats","stream":id}));
            if stats["failure"].is_string() {
                break Ok::<_, anyhow::Error>(stats);
            }
            sleep(Duration::from_millis(10)).await;
        }
    }).await;
    ffi(json!({"op":"btClose","stream":id}));
    let stats = result??;
    assert_eq!(stats["metadataStats"]["handshakes"], 1);
    assert_eq!(stats["metadataStats"]["tcpConnections"], 1);
    assert_eq!(stats["tcpConnections"], 0);
    assert_eq!(stats["handshakes"], 0);
    assert_eq!(stats["observedTcp"], false);
    assert_eq!(stats["observedHandshake"], false);
    assert_eq!(stats["headerReady"], false);
    Ok(())
}

// Each probe uses an independent session with a short common deadline, no
// DHT or trackers, no client listener and a single loopback endpoint.
async fn probe(case: &str) -> Result<()> {
    let cache = tempfile::tempdir()?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let transfer = test_transfer();
    let deadline = Duration::from_millis(600);
    let session = Session::new_with_opts(
        cache.path().into(),
        SessionOptions {
            peer_id: Some(Id20::new([42; 20])),
            disable_dht: true,
            disable_dht_persistence: true,
            handshake_stats: transfer.handshakes.clone(),
            cancellation_token: Some(transfer.stop.child_token()),
            peer_opts: Some(PeerConnectionOptions {
                read_write_timeout: Some(deadline),
                ..Default::default()
            }),
            ..Default::default()
        },
    ).await?;
    ensure!(session.tcp_listen_port().is_none());
    let (_, torrent, hash) = fixture(true).await?;
    let video = manifest::validate(&torrent, Some(hash), vec![], &safety::MediaSafety::new()?)?;
    let handle = add_video(&session, &video, AddTorrentOptions {
        initial_peers: Some(vec![listener.local_addr()?]),
        disable_trackers: true,
        ..Default::default()
    }).await?;
    let (mut socket, mut reply) = accept(&listener).await?;
    let start = Instant::now();
    match case {
        "protocol" => reply[1] ^= 1,
        "length" => reply[0] = 18,
        "hash" => reply[28] ^= 1,
        "self" => reply[48..].fill(42),
        "partial" => socket.write_all(&reply[..67]).await?,
        "short" => {
            reply[20..28].fill(0);
            socket.write_all(&reply).await?;
        }
        "slow" => {
            socket.write_all(&reply[..1]).await?;
            sleep(Duration::from_millis(350)).await;
            socket.write_all(&reply[1..48]).await?;
        }
        "cancel" => transfer.stop.cancel(),
        "retry-timeout" => sleep(Duration::from_millis(350)).await,
        "eof" | "bad-negotiation" => {}
        _ => anyhow::bail!("unknown probe"),
    }
    let rejected = matches!(case, "protocol" | "length" | "hash" | "self");
    if rejected {
        socket.write_all(&reply).await?;
    }
    if case != "slow" {
        let _ = socket.shutdown().await;
    }
    let retry = matches!(case, "eof" | "bad-negotiation" | "retry-timeout");
    if retry {
        let (mut second, _) = listener.accept().await?;
        second.read_exact(&mut [0; 96]).await?;
        if case == "bad-negotiation" {
            second.write_all(&[0; 96]).await?;
        }
        if case == "retry-timeout" {
            ensure!(matches!(second.read_u8().await, Err(_)));
        }
    }
    if case == "slow" {
        ensure!(socket.read_u8().await.is_err());
    }
    if case == "slow" || case == "retry-timeout" {
        ensure!(start.elapsed() < Duration::from_millis(850), "deadline extended");
    }
    // Wait beyond a monitor tick and reject any unexpected connection.
    ensure!(timeout(Duration::from_millis(450), listener.accept()).await.is_err());
    transfer.update_stats(&handle, false)?;
    let mut state = transfer.state.lock().unwrap().clone();
    transfer.connection_stats(&mut state);
    transfer.stop.cancel();
    assert_eq!(state["observedTcp"], true, "{case}");
    assert_eq!(state["tcpConnections"], if retry { 2 } else { 1 }, "{case}");
    assert_eq!(state["handshakes"], u64::from(case == "short"), "{case}");
    assert_eq!(state["observedHandshake"], case == "short", "{case}");
    assert_eq!(state["handshakeNoData"], u64::from(case == "short"), "{case}");
    assert_eq!(state["handshakeRejected"], u64::from(rejected || case == "bad-negotiation"), "{case}");
    assert_eq!(state["handshakePartial"], u64::from(case == "partial"), "{case}");
    assert_eq!(state["handshakeEof"], u64::from(retry) + u64::from(case == "eof"), "{case}");
    assert_eq!(state["handshakeTimeout"], u64::from(case == "slow" || case == "retry-timeout"), "{case}");
    assert_eq!(state["negotiationAttempts"], u64::from(retry), "{case}");
    assert_eq!(state["negotiatedHandshakes"], 0);
    assert_eq!(state["peers"], 0);
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn handshake_failures_are_distinct_and_bounded() -> Result<()> {
    let mut cases = JoinSet::new();
    for case in [
        "protocol", "length", "hash", "self", "partial", "short", "slow",
        "cancel", "retry-timeout", "eof", "bad-negotiation",
    ] {
        cases.spawn(async move {
            timeout(Duration::from_secs(5), probe(case)).await.context(case)?.context(case)
        });
    }
    while let Some(result) = cases.join_next().await {
        result??;
    }
    Ok(())
}

// Optional external seeder. The test can only dial a loopback port and
// requires the fixed, tracker-free synthetic V1 fixture. No production
// address validator or FFI option is changed.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires the independent MonoTorrent loopback fixture"]
async fn monotorrent_fixture() -> Result<()> {
    let port: u16 = std::env::var("TOGATA_BT_FIXTURE_PORT")?.parse()?;
    let mode = std::env::var("TOGATA_BT_FIXTURE_MODE")?;
    let metadata = std::env::var("TOGATA_BT_FIXTURE_METADATA").ok();
    let cache = tempfile::tempdir()?;
    let open = json!({
        "op":"btOpen",
        "peer":SocketAddr::from(([127, 0, 0, 1], port)),
        "input":"magnet:?xt=urn:btih:0962248C35F872EDEBA96128881DFA8AB0B9E4A2",
        "folder":cache.path(), "metadata":metadata,
    });
    let id = ffi(open)["stream"].clone();
    ensure!(id.is_string());
    let status = || ffi(json!({"op":"btStats","stream":id}));
    let result = timeout(Duration::from_secs(24), async {
        let url = loop {
            let stats = status();
            ensure!(stats["failure"].is_null(), "fixture transfer failed");
            if let Some(url) = stats["url"].as_str() {
                break url.to_owned();
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        };
        let mut expected = (0..131072)
            .map(|i| ((i * 31 + i / 251 + 17) & 255) as u8)
            .collect::<Vec<_>>();
        expected[..12].copy_from_slice(b"\0\0\0\x18ftypisom");
        for (from, to) in [(0, 8191), (0, 65535), (65525, 65555), (123000, 131071)] {
            let (headers, bytes) = range(&url, &format!("{from}-{to}")).await?;
            ensure!(headers.starts_with("HTTP/1.1 206"));
            ensure!(bytes == expected[from..=to], "incorrect fixture bytes");
        }
        while status()["verifiedPieces"].as_u64().unwrap_or(0) < 2 {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        Ok::<_, anyhow::Error>(())
    }).await;
    let mut stats = status();
    ffi(json!({"op":"btClose","stream":id}));
    let fields = stats.as_object_mut().unwrap();
    for key in ["url", "audioUrl", "stream", "name", "failure"] {
        fields.remove(key);
    }
    println!("mode={mode} prefetched={} {stats}", metadata.is_some());
    result??;
    ensure!(stats["headerReady"] == true);
    ensure!(stats["pieceBytes"] == 65536);
    ensure!(stats["verifiedPieces"] == 2);
    for (stage, skipped) in [(&stats, false), (&stats["metadataStats"], metadata.is_some())] {
        if skipped {
            ensure!(stage["handshakes"] == 0);
            continue;
        }
        ensure!(stage["handshakes"] == 1);
        if mode == "PlainText" {
            ensure!(stage["negotiationAttempts"] == 0);
            ensure!(stage["negotiatedHandshakes"] == 0);
            ensure!(stage["tcpConnections"] == 1);
        } else {
            ensure!(stage["negotiationAttempts"] == 1);
            ensure!(stage["negotiatedHandshakes"] == 1);
            ensure!(stage["tcpConnections"] == 2);
            ensure!(stage["handshakeEof"] == 1);
        }
    }
    Ok(())
}
