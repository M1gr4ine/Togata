use super::*;
use librqbit::{CreateTorrentOptions, create_torrent};
use librqbit::{Magnet, dht::Id20};
use tokio::io::AsyncWriteExt;

mod handshake;
mod v2;

pub(crate) fn ffi(request: Value) -> Value {
    let json = CString::new(request.to_string()).unwrap();
    unsafe {
        let response = togata_core_command(json.as_ptr());
        let parsed = serde_json::from_slice(CStr::from_ptr(response).to_bytes());
        togata_core_free(response);
        parsed.unwrap()
    }
}

pub(crate) fn test_transfer() -> Arc<Transfer> {
    Arc::new(Transfer {
        allow_network_change: false,
        directory_reply: Mutex::default(),
        quota: None,
        stop: CancellationToken::new(),
        handshakes: Arc::default(),
        state: Mutex::new(json!({})),
        read: Mutex::default(),
        keep: AtomicBool::new(false),
        recent: Mutex::default(),
        webseed: OnceLock::new(),
        served: AtomicU64::new(0),
    })
}

#[test]
fn network_permissions_are_opt_in_and_disabled_for_every_probe() -> Result<()> {
    let original: Open = serde_json::from_value(json!({"input":"original"}))?;
    let defaults = original.network.for_open(false)?;
    assert!(!defaults.listen && !defaults.holepunch && !defaults.upnp && !defaults.web_seed);
    assert!(!defaults.auto_playback && !defaults.allow_network_change);
    let options = json!({
        "input":"example", "listen":true, "upnp":true, "autoPlayback":true, "allowNetworkChange":true,
        "holepunch":true, "webSeed":true, "webSeedUrls":["https://cdn.example/movie.mp4"]
    });
    let open: Open = serde_json::from_value(options.clone())?;
    let enabled = open.network.for_open(false)?;
    assert!(enabled.listen && enabled.upnp && enabled.holepunch && enabled.web_seed);
    assert!(enabled.auto_playback && enabled.allow_network_change);
    assert_eq!(enabled.web_seed_urls.len(), 1);
    let probe = enabled.for_open(true)?;
    assert!(!probe.listen && !probe.upnp && !probe.holepunch && !probe.web_seed);
    assert!(!probe.auto_playback && !probe.allow_network_change);
    assert!(probe.web_seed_urls.is_empty());

    let no_listener: Open = serde_json::from_value(json!({"input":"sample","upnp":true}))?;
    assert!(!no_listener.network.for_open(false)?.upnp);
    let mut excessive = options;
    excessive["webSeedUrls"] = json!(vec!["https://cdn.example/video.mp4"; 9]);
    let request: Open = serde_json::from_value(excessive)?;
    assert!(request.network.for_open(false).is_err());
    Ok(())
}

mod webseed_playback;

#[tokio::test]
async fn directory_and_peer_manifests_race_without_losing_ready_suppliers() -> Result<()> {
    use base64::{Engine, engine::general_purpose::STANDARD};
    use manifest::{DirectoryReply::*, with_directory};
    use std::future::{pending, ready};
    use tokio::sync::oneshot::channel;

    let address = "127.0.0.1:8008".parse()?;
    let from_peer = || ready(Ok((vec![1], vec![address])));
    let (send, receive) = channel();
    let result = timeout(
        Duration::from_millis(250),
        with_directory(Some(receive), from_peer()),
    )
    .await??;
    assert_eq!(result, (vec![1], vec![address]));
    assert!(send.send(Unavailable).is_err(), "late reply was retained");

    let (send, receive) = channel();
    send.send(Data(STANDARD.encode([2]))).unwrap();
    let result = with_directory(Some(receive), from_peer()).await?;
    assert_eq!(result, (vec![2], vec![address]));

    let (send, receive) = channel();
    send.send(Unavailable).unwrap();
    assert_eq!(with_directory(Some(receive), from_peer()).await?.0, [1]);
    for failure in [Invalid, Data("invalid!".to_owned())] {
        let (send, receive) = channel();
        send.send(failure).unwrap();
        assert!(with_directory(Some(receive), from_peer()).await.is_err());
    }
    let (send, receive) = channel();
    let supplied = async {
        tokio::task::yield_now().await;
        send.send(Data(STANDARD.encode([3]))).unwrap();
    };
    let ((), result) = tokio::join!(supplied, with_directory(Some(receive), pending()));
    assert_eq!(result?, (vec![3], vec![]));
    Ok(())
}

#[tokio::test]
async fn change_while_opening_disconnects_protected_peers_and_ignores_late_metadata() -> Result<()>
{
    let root = tempfile::tempdir()?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let input = Magnet::from_id20(Id20::new([5; 20]), vec![], None).to_string();
    for allow in [false, true] {
        let opened = ffi(json!({
            "op":"btOpen", "input":input, "peer":listener.local_addr()?,
            "folder":root.path(), "directory":true, "autoPlayback":true,
            "pendingMetadata":true, "allowNetworkChange":allow,
        }));
        let id = opened["stream"].as_str().context("open failed")?;
        let (mut peer, _) = timeout(Duration::from_secs(3), listener.accept()).await??;
        peer.read_exact(&mut [0; 68]).await?;
        // Target only this session. Other offline tests use the same FFI registry.
        OPEN.lock().unwrap().get_mut(id).unwrap().network_changed();
        let stats = || ffi(json!({"op":"btStats","stream":id}));
        if allow {
            assert!(stats()["failure"].is_null());
            assert!(
                timeout(Duration::from_millis(100), peer.read(&mut [0]))
                    .await
                    .is_err()
            );
        } else {
            assert_eq!(
                timeout(Duration::from_secs(3), peer.read(&mut [0])).await??,
                0
            );
            assert_eq!(
                ffi(json!({"op":"btMetadata","stream":id,"invalid":true})),
                json!({})
            );
            assert_eq!(stats()["failureCode"], "bt-network-changed");
            assert!(stats()["url"].is_null());
        }
        ffi(json!({"op":"btClose","stream":id}));
        assert!(stats()["error"].is_string());
    }
    Ok(())
}

#[tokio::test]
async fn late_directory_manifest_cannot_replace_the_requested_identity() -> Result<()> {
    use base64::{Engine, engine::general_purpose::STANDARD};
    let root = tempfile::tempdir()?;
    let path = root.path().join("sample-video.mp4");
    std::fs::write(&path, vec![1; 32768])?;
    let other = create_torrent(&path, Default::default()).await?;
    let wrong = Id20::new([7; 20]);
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let mut request = json!({
        "op":"btOpen", "input":Magnet::from_id20(wrong, vec![], None).to_string(),
        "directory":true, "autoPlayback":true, "pendingMetadata":true,
        "folder":root.path().join("cache"), "peer":listener.local_addr()?,
        "probe":true,
    });
    assert!(ffi(request.clone())["error"].is_string());
    request["probe"] = json!(false);
    request["webSeed"] = json!(true);
    assert!(ffi(request.clone())["error"].is_string());
    request["webSeed"] = json!(false);
    let stream = ffi(request)["stream"].clone();
    assert!(stream.is_string());
    let reply =
        json!({"op":"btMetadata","stream":stream,"metadata":STANDARD.encode(other.as_bytes()?)});
    assert_eq!(ffi(reply.clone()), json!({}));
    let failed = timeout(Duration::from_secs(3), async {
        loop {
            let state = ffi(json!({"op":"btStats","stream":stream}));
            if state["failure"].is_string() {
                break state;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await?;
    assert_eq!(failed["failure"], "BT 清单与磁力链接不一致");
    assert!(failed["url"].is_null());
    ffi(json!({"op":"btClose","stream":stream}));
    assert!(ffi(reply)["error"].is_string());
    Ok(())
}

#[test]
fn seek_interrupts_only_the_captured_read() {
    let transfer = test_transfer();
    let id = "seek-test";
    OPEN.lock()
        .unwrap()
        .insert(id.into(), BtSession::Active(transfer.clone()));
    let capture = || ffi(json!({"op":"btSeekArm","stream":id}))["ticket"].clone();
    let interrupt = |ticket: &Value| {
        ffi(json!({"op":"btSeek","stream":id,"ticket":ticket}))["interrupted"] == true
    };
    let first = transfer.begin_body();
    assert_eq!(capture(), Value::Null);
    let read = transfer.begin_read(&first).unwrap();
    let stale = capture();
    assert!(stale.is_u64());
    let next = transfer.begin_body();
    let pending = transfer.begin_read(&next).unwrap();
    drop(read);
    assert!(first.is_cancelled());
    assert!(!interrupt(&stale));
    assert!(!next.is_cancelled());
    let latest = capture();
    assert!(interrupt(&latest));
    assert!(next.is_cancelled());
    assert!(!interrupt(&latest));
    drop(pending);
    let final_body = transfer.begin_body();
    let _waiting = transfer.begin_read(&final_body).unwrap();
    ffi(json!({"op":"btClose","stream":id}));
    assert!(final_body.is_cancelled());
}

async fn range(url: &str, request: &str) -> Result<(String, Vec<u8>)> {
    let (host, path) = url
        .strip_prefix("http://")
        .unwrap()
        .split_once('/')
        .unwrap();
    let mut conn = tokio::net::TcpStream::connect(host).await?;
    let headers = format!(
        "GET /{path} HTTP/1.1\r\nHost: {host}\r\nRange: bytes={request}\r\nConnection: close\r\n\r\n"
    );
    conn.write_all(headers.as_bytes()).await?;
    let mut response = vec![];
    conn.read_to_end(&mut response).await?;
    let boundary = response
        .windows(4)
        .position(|s| s == b"\r\n\r\n")
        .context("missing HTTP headers")?;
    Ok((
        String::from_utf8(response[..boundary].to_vec())?,
        response[boundary + 4..].to_vec(),
    ))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn loopback_seed_to_decoder_and_close() -> Result<()> {
    let seed = tempfile::tempdir()?;
    let ffmpeg = std::env::var_os("TOGATA_TEST_FFMPEG")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            let cached = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../.tools/engine/ffmpeg/ffmpeg.exe");
            if cached.is_file() {
                cached
            } else {
                PathBuf::from("ffmpeg")
            }
        });
    let film = seed.path().join("movie.mp4");
    if let Some(sample) = std::env::var_os("TOGATA_TEST_BT_SAMPLE") {
        std::fs::copy(sample, &film)?;
    } else {
        let generated = std::process::Command::new(&ffmpeg)
            .args([
                "-nostdin",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=size=854x480:rate=24",
                "-t",
                "4",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-crf",
                "17",
                "-movflags",
                "+faststart",
            ])
            .arg(&film)
            .output()
            .context("FFmpeg is required to generate the BT playback fixture")?;
        ensure!(
            generated.status.success(),
            "FFmpeg could not generate the BT playback fixture: {}",
            String::from_utf8_lossy(&generated.stderr)
        );
    }
    let data = std::fs::read(&film)?;
    ensure!(
        data.len() > 300_000,
        "BT sample is too small for the cross-piece read"
    );
    std::fs::write(seed.path().join("attachment.txt"), b"not a movie")?;
    let torrent = create_torrent(
        seed.path(),
        CreateTorrentOptions {
            piece_length: Some(256 * 1024),
            ..Default::default()
        },
    )
    .await?;
    let bytes = torrent.as_bytes()?;
    let server = Session::new_with_opts(
        seed.path().into(),
        SessionOptions {
            disable_dht: true,
            listen_port_range: Some(0..1),
            listen_loopback_only: true,
            ..Default::default()
        },
    )
    .await?;
    let handle = server
        .add_torrent(
            AddTorrent::from_bytes(bytes.clone()),
            Some(AddTorrentOptions {
                output_folder: Some(seed.path().to_str().unwrap().into()),
                overwrite: true,
                ..Default::default()
            }),
        )
        .await?
        .into_handle()
        .unwrap();
    timeout(Duration::from_secs(10), handle.wait_until_completed()).await??;
    let peer = format!("127.0.0.1:{}", server.tcp_listen_port().unwrap());
    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    verify_stalled_start(&bytes, torrent.info_hash(), peer.parse()?).await?;
    let input = Magnet::from_id20(torrent.info_hash(), vec![], None).to_string();
    let cache = tempfile::tempdir()?;
    let open = json!({"op":"btOpen", "input":input,"peer":peer,"folder":cache.path()});
    let id = ffi(open)["stream"].clone();
    let status = json!({"op":"btStats","stream":id}).to_string();
    let uri = timeout(Duration::from_secs(25), async {
        loop {
            let reply = command(status.as_bytes()).unwrap();
            assert!(reply["failure"].is_null(), "{reply}");
            if let Some(url) = reply["url"].as_str() {
                assert_eq!(reply["headerReady"], true);
                assert_eq!(reply["metadataStats"]["handshakes"], 1);
                assert_eq!(reply["handshakes"], 1);
                assert_eq!(reply["negotiationAttempts"], 0);
                assert_eq!(reply["name"], "movie.mp4");
                assert_eq!(reply["bytes"], data.len());
                break url.to_owned();
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .context("local swarm did not produce a video")?;
    for (from, to) in [
        (0, 1023),
        (data.len() - 12000, data.len() - 1),
        (262124, 300000),
    ] {
        let (head, body) = timeout(
            Duration::from_secs(10),
            range(&uri, &format!("{from}-{to}")),
        )
        .await??;
        assert!(head.starts_with("HTTP/1.1 206"), "{head}");
        assert_eq!(body, data[from..=to]);
    }
    let (head, _) = range(&uri, &format!("{}-", data.len())).await?;
    assert!(head.starts_with("HTTP/1.1 416"));
    let (head, _) = range(&uri.replace("/video.", "/other."), "0-10").await?;
    assert!(head.starts_with("HTTP/1.1 404"));
    let (head, _) = range(&format!("{uri}?ignored=1"), "0-10").await?;
    assert!(head.starts_with("HTTP/1.1 404"));
    let decoded = std::process::Command::new(ffmpeg)
        .args([
            "-nostdin",
            "-v",
            "error",
            "-rw_timeout",
            "15000000",
            "-ss",
            "2",
            "-i",
            &uri,
            "-map",
            "0:v:0",
            "-frames:v",
            "1",
            "-vf",
            "scale=32:32",
            "-pix_fmt",
            "rgb24",
            "-f",
            "rawvideo",
            "pipe:1",
        ])
        .output()?;
    assert!(
        decoded.status.success(),
        "FFmpeg failed to decode the local swarm: {}",
        String::from_utf8_lossy(&decoded.stderr)
    );
    assert_eq!(decoded.stdout.len(), 32 * 32 * 3);
    command(json!({"op":"btKeep","stream":id}).to_string().as_bytes())?;
    command(json!({"op":"btClose","stream":id}).to_string().as_bytes())?;
    assert!(command(status.as_bytes()).is_err());
    assert!(
        RECENT
            .lock()
            .unwrap()
            .get(&Identity::V1(torrent.info_hash()))
            .is_some()
    );
    let address = uri
        .strip_prefix("http://")
        .unwrap()
        .split_once('/')
        .unwrap()
        .0;
    timeout(Duration::from_secs(4), async {
        while tokio::net::TcpStream::connect(address).await.is_ok() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .context("BT listener still reachable after close")?;
    timeout(Duration::from_secs(4), async {
        while cache.path().read_dir().unwrap().next().is_some() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .context("BT cache not removed after close")?;
    let wrong = "0000000000000000000000000000000000000000".parse().unwrap();
    assert!(manifest::validate(&bytes, Some(wrong), vec![]).is_err());
    // Exercise the same seed through a raw local v1 .torrent. It must not
    // fetch magnet metadata or consult the recently warmed magnet entry.
    let local = tempfile::tempdir()?;
    let path = local.path().join("movie.torrent");
    std::fs::write(&path, &bytes)?;
    let opened =
        ffi(json!({"op":"btOpen","input":path,"peer":peer,"folder":cache.path(),"probe":true}));
    let local_id = &opened["stream"];
    let state = timeout(Duration::from_secs(10), async {
        loop {
            let state = ffi(json!({"op":"btStats","stream":local_id}));
            if state["url"].is_string() || state["failure"].is_string() {
                break state;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await?;
    assert_eq!(state["metadataStats"]["tcpConnections"], 0);
    assert_eq!(state["headerReady"], true);
    let uri = state["url"].as_str().context("V1 local seed failed")?;
    let (headers, body) = timeout(Duration::from_secs(10), range(uri, "262124-300000")).await??;
    ensure!(headers.starts_with("HTTP/1.1 206") && body == data[262124..=300000]);
    ffi(json!({"op":"btClose","stream":local_id}));
    server.stop().await;
    Ok(())
}

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
async fn verify_stalled_start(bytes: &[u8], hash: Id20, peer: SocketAddr) -> Result<()> {
    let cache = tempfile::tempdir()?;
    let transfer = test_transfer();
    let session = Session::new_with_opts(
        cache.path().into(),
        SessionOptions {
            handshake_stats: transfer.handshakes.clone(),
            disable_dht: true,
            ..Default::default()
        },
    )
    .await?;
    let video = manifest::validate(bytes, None, vec![])?;
    let options = |peers| AddTorrentOptions {
        only_files: Some(vec![video.index]),
        initial_peers: Some(peers),
        storage_factory: Some(
            storage::SelectedStorage {
                folder: cache.path().into(),
                video: video.index,
            }
            .boxed(),
        ),
        ..Default::default()
    };
    // The primary manifest wins after the supplementary request has started.
    // No trackers or other peers can provide the missing video header.
    let input = manifest::MagnetInput {
        id: Identity::V1(hash),
        trackers: vec![],
    };
    // YTS answers while the supplementary peer is still being asked
    // for metadata. Its address must remain available for piece zero.
    let (send, receive) = tokio::sync::oneshot::channel();
    let mut extras = Some(Box::pin(async {
        use base64::{Engine, engine::general_purpose::STANDARD};
        send.send(manifest::DirectoryReply::Data(STANDARD.encode(bytes)))
            .unwrap();
        Some(vec![peer])
    }));
    let (catalog, suppliers) = timeout(
        Duration::from_secs(1),
        transfer.metadata_with_discovery(
            &session,
            &input,
            std::future::pending(),
            &mut extras,
            true,
            Some(receive),
        ),
    )
    .await??;
    assert_eq!(catalog, bytes);
    assert_eq!(suppliers, [peer]);
    assert!(extras.is_none());
    let (started, pending) = tokio::sync::oneshot::channel();
    let (response, wait) = tokio::sync::oneshot::channel();
    let mut lookup = Some(Box::pin(async {
        transfer.state.lock().unwrap()["discovery"] = json!("retryPending");
        started.send(()).unwrap();
        wait.await.ok()
    }));
    let fetch = async {
        pending.await?;
        Ok((bytes.to_vec(), vec![]))
    };
    let (data, seen) = timeout(
        Duration::from_millis(400),
        transfer.metadata_with_discovery(&session, &input, fetch, &mut lookup, true, None),
    )
    .await??;
    assert_eq!(data, bytes);
    assert!(seen.is_empty());
    assert!(lookup.is_some());
    response.send(vec![peer]).unwrap();
    // A valid but empty peer disconnects before a monitor tick. Its event
    // must survive the in-place addition of a better source.
    let empty = TcpListener::bind("127.0.0.1:0").await?;
    let stalled = add_video(&session, &video, options(vec![empty.local_addr()?])).await?;
    timeout(Duration::from_secs(3), async {
        let (mut socket, mut response) = handshake::accept(&empty).await?;
        response[20..28].fill(0);
        socket.write_all(&response).await?;
        socket.shutdown().await?;
        drop(empty);
        while transfer.handshakes.video().handshake_no_data == 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Ok::<_, anyhow::Error>(())
    })
    .await??;
    assert_eq!(transfer.handshakes.video().handshakes, 1);
    let ready = timeout(
        Duration::from_secs(15),
        transfer.head_with_discovery(&stalled, &video, lookup, None, cache.path(), true),
    )
    .await??;
    assert!(Arc::ptr_eq(&stalled, &ready));
    assert!(ready.stats().live.unwrap().snapshot.fetched_bytes > 0);
    transfer.update_stats(&ready, false)?;
    transfer.connection_stats(&mut transfer.state.lock().unwrap());
    assert_eq!(transfer.state.lock().unwrap()["headerReady"], true);
    assert_eq!(transfer.state.lock().unwrap()["handshakes"], 2);
    assert_eq!(transfer.state.lock().unwrap()["handshakeNoData"], 1);
    assert_eq!(transfer.state.lock().unwrap()["observedHandshake"], true);
    assert_eq!(transfer.state.lock().unwrap()["observedTcp"], true);
    session.stop().await;

    let client = Session::new_with_opts(
        cache.path().into(),
        SessionOptions {
            disable_dht: true,
            ..Default::default()
        },
    )
    .await?;
    let mut lookup = Some(std::future::ready(Some(vec![peer])));
    let initial_error = std::future::ready(Err(anyhow::anyhow!("mock primary lookup failure")));
    let (metadata, sources) = timeout(
        Duration::from_secs(5),
        transfer.metadata_with_discovery(&client, &input, initial_error, &mut lookup, true, None),
    )
    .await??;
    assert!(lookup.is_none());
    assert!(sources.contains(&peer));
    assert_eq!(
        manifest::validate(&metadata, Some(hash), vec![])?.name,
        video.name
    );
    client.stop().await;
    Ok(())
}

#[test]
fn fresh_and_verified_peers_stay_ahead_of_older_addresses() {
    let first: SocketAddr = "127.0.0.1:9100".parse().unwrap();
    let old = "127.0.0.1:5100".parse().unwrap();
    assert_eq!(
        prioritized_peers(vec![first, first], vec![old, first]),
        vec![first, old]
    );
}

#[test]
fn refuses_renamed_executable() {
    let sample = b"MZ\0\0untrusted executable content";
    for ext in ["mp4", "mkv", "mov", "webm", "ts", "avi"] {
        assert!(!manifest::matches_container(ext, sample));
    }
}

#[tokio::test]
async fn selects_real_movie_over_larger_excerpts_and_disguised_files() -> Result<()> {
    let seed = tempfile::tempdir()?;
    std::fs::create_dir(seed.path().join("extras"))?;
    std::fs::write(seed.path().join("feature.mp4"), [3; 16384])?;
    std::fs::write(seed.path().join("movie.exe.mp4"), [4; 32768])?;
    std::fs::write(seed.path().join("extras/behind-scenes.mp4"), [5; 65536])?;
    let created = create_torrent(seed.path(), CreateTorrentOptions::default()).await?;
    let video = manifest::validate(&created.as_bytes()?, Some(created.info_hash()), vec![])?;
    assert_eq!((video.name.as_str(), video.bytes), ("feature.mp4", 16384));
    assert!(manifest::validate_encoding(b"d1:ai1e1:ai2ee").is_err());
    Ok(())
}

#[tokio::test]
async fn episode_selection_v1_matches_an_exact_safe_basename() -> Result<()> {
    let seed = tempfile::tempdir()?;
    std::fs::create_dir(seed.path().join("season1"))?;
    std::fs::create_dir(seed.path().join("season2"))?;
    std::fs::write(seed.path().join("第01集.mp4"), [1; 16384])?;
    std::fs::write(seed.path().join("第02集.mp4"), [2; 65536])?;
    std::fs::write(seed.path().join("season1/第03集.mp4"), [3; 32768])?;
    std::fs::write(seed.path().join("season2/第03集.mp4"), [4; 49152])?;
    std::fs::write(seed.path().join("preview.sample.mp4"), [5; 131072])?;
    let created = create_torrent(seed.path(), CreateTorrentOptions::default()).await?;
    let bytes = created.as_bytes()?;
    let expected = Some(Identity::V1(created.info_hash()));
    let open = |data: &[u8], file| manifest::validate_request(data, expected, vec![], file);

    let first = open(&bytes, Some("第01集.mp4"))?;
    assert_eq!((first.name.as_str(), first.bytes), ("第01集.mp4", 16384));
    let second = open(&first.torrent, Some("第02集.mp4"))?;
    assert_eq!((second.name.as_str(), second.bytes), ("第02集.mp4", 65536));
    assert_ne!(first.index, second.index);
    assert_eq!(open(&bytes, None)?.index, second.index);
    assert_eq!(first.torrent, second.torrent);
    for name in ["第01集.MP4", "missing.mp4", "preview.sample.mp4"] {
        let error = open(&bytes, Some(name))
            .err()
            .context("accepted wrong file")?;
        assert!(error.to_string().contains("没有指定"));
    }
    let duplicate = open(&bytes, Some("第03集.mp4"))
        .err()
        .context("accepted ambiguous file")?;
    assert!(duplicate.to_string().contains("多个同名"));
    Ok(())
}

#[test]
fn episode_selection_rejects_paths_before_starting_a_transfer() {
    for invalid in [
        "",
        "../episode.mp4",
        r"dir\episode.mp4",
        "C:episode.mp4",
        "NUL.mp4",
    ] {
        let request = json!({"op":"btOpen","input":"unused","episodeFile":invalid}).to_string();
        let error = command(request.as_bytes())
            .err()
            .expect("accepted unsafe episodeFile");
        assert!(error.to_string().contains("有效的单个文件名"));
    }
}

#[tokio::test]
async fn rejects_unsafe_unicode_aliases_and_malformed_v2_identity() -> Result<()> {
    use librqbit_bencode::{BencodeValue, ByteBuf, bencode_serialize_to_writer, dyn_from_bytes};

    let seed = tempfile::tempdir()?;
    std::fs::write(seed.path().join("feature.mp4"), [3; 16384])?;
    std::fs::write(seed.path().join("notes.txt"), [4; 1])?;
    let created = create_torrent(seed.path(), CreateTorrentOptions::default()).await?;
    let bytes = created.as_bytes()?;
    assert!(manifest::validate(&bytes, None, vec![]).is_ok());
    let mut meta = dyn_from_bytes::<ByteBuf>(&bytes)?;
    let BencodeValue::Dict(ref mut top) = meta else {
        panic!("invalid torrent fixture")
    };
    let Some(BencodeValue::Dict(info)) = top.get_mut(&ByteBuf(b"info")) else {
        panic!("fixture missing info")
    };
    let Some(BencodeValue::List(files)) = info.get_mut(&ByteBuf(b"files")) else {
        panic!("fixture missing paths")
    };
    for (entry, alias) in files
        .iter_mut()
        .zip([b"feature.mp4".as_slice(), b"FEATURE.MP4"])
    {
        let BencodeValue::Dict(entry) = entry else {
            panic!("fixture missing file dictionary")
        };
        entry.insert(
            ByteBuf(b"path.utf-8"),
            BencodeValue::List(vec![BencodeValue::Bytes(ByteBuf(alias))]),
        );
    }
    let mut invalid = Vec::new();
    bencode_serialize_to_writer(&meta, &mut invalid)?;
    let bad = manifest::validate(&invalid, None, vec![])
        .err()
        .expect("duplicate Unicode path accepted");
    assert!(bad.to_string().contains("碰撞"));

    let BencodeValue::Dict(ref mut top) = meta else {
        panic!("invalid torrent fixture")
    };
    let Some(BencodeValue::Dict(info)) = top.get_mut(&ByteBuf(b"info")) else {
        panic!("fixture missing info")
    };
    info.insert(
        ByteBuf(b"name.utf-8"),
        BencodeValue::Bytes(ByteBuf(b"NUL.mp4")),
    );
    invalid.clear();
    bencode_serialize_to_writer(&meta, &mut invalid)?;
    let bad = manifest::validate(&invalid, None, vec![])
        .err()
        .expect("reserved Unicode name accepted");
    assert!(bad.to_string().contains("不安全"));
    let link = format!("magnet:?xt=urn:btmh:1220{}", "0".repeat(63));
    assert!(manifest::MagnetInput::parse(&link, false).is_err());
    Ok(())
}

#[tokio::test]
async fn drops_excess_and_slow_loopback_connections() -> Result<()> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let address = listener.local_addr()?;
    let server = tokio::spawn(serve_ranges(
        listener,
        Router::new().route("/", get(|| async { "body" })),
    ));
    let mut incomplete = Vec::new();
    for _ in 0..16 {
        let mut client = tokio::net::TcpStream::connect(address).await?;
        client.write_all(b"G").await?;
        incomplete.push(client);
    }
    let mut extra = tokio::net::TcpStream::connect(address).await?;
    let _ = extra
        .write_all(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        .await;
    let mut first = [0u8; 1];
    let ready = timeout(Duration::from_secs(2), extra.read(&mut first)).await?;
    assert!(
        matches!(ready, Ok(0))
            || ready.is_err_and(|error| {
                matches!(
                    error.kind(),
                    std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::BrokenPipe
                )
            }),
        "17th connection was served"
    );
    let mut output = Vec::new();
    timeout(
        Duration::from_secs(7),
        incomplete[0].read_to_end(&mut output),
    )
    .await??;
    assert!(output.is_empty() || output.starts_with(b"HTTP/1.1 408"));
    server.abort();
    Ok(())
}

#[test]
fn accepts_the_same_base32_and_case_variants_as_the_catalog() -> Result<()> {
    let direct = manifest::MagnetInput::parse(
        "magnet:?XT=URN%3Abtih%3Aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        false,
    )?
    .unwrap();
    assert_eq!(
        direct.id.wire(),
        "0000000000000000000000000000000000000000".parse::<Id20>()?
    );
    Ok(())
}

#[test]
fn metadata_magnets_only_carry_approved_trackers() -> Result<()> {
    let link = format!(
        "magnet:?xt=urn:btih:{}&tr=http://127.0.0.1/bad&tr={}&tr={}",
        "0".repeat(40),
        TRACKERS[0],
        TRACKERS[0]
    );
    let directory = manifest::MagnetInput::parse(&link, true)?.unwrap();
    assert_eq!(Magnet::parse(&directory.address())?.trackers, TRACKERS);
    let pasted = manifest::MagnetInput::parse(&link, false)?.unwrap();
    assert_eq!(Magnet::parse(&pasted.address())?.trackers, [TRACKERS[0]]);
    Ok(())
}

#[test]
fn only_public_compact_tracker_peers_are_accepted() -> Result<()> {
    let mut reply = b"d5:peers18:".to_vec();
    reply.extend([
        127, 0, 0, 1, 0x1a, 0xe1, 198, 18, 0, 1, 0x1a, 0xe1, 8, 8, 8, 8, 0x1a, 0xe1,
    ]);
    reply.push(b'e');
    assert_eq!(
        discovery::compact(&reply, true)?,
        vec!["8.8.8.8:6881".parse()?]
    );
    assert!(discovery::compact(b"d5:peers1:xe", true).is_err());
    Ok(())
}
