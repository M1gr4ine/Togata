use super::*;
use librqbit::Magnet;
use librqbit::{CreateTorrentOptions, create_torrent};
use tokio::io::AsyncWriteExt;

fn ffi(request: Value) -> Value {
    let json = CString::new(request.to_string()).unwrap();
    unsafe {
        let response = togata_core_command(json.as_ptr());
        let parsed = serde_json::from_slice(CStr::from_ptr(response).to_bytes());
        togata_core_free(response);
        parsed.unwrap()
    }
}

#[test]
fn seek_interrupts_only_the_captured_read() {
    let transfer = Arc::new(Transfer {
        stop: CancellationToken::new(),
        state: Mutex::new(json!({})),
        read: Mutex::default(),
        keep: AtomicBool::new(false),
        recent: Mutex::default(),
        scan_declined: Arc::new(AtomicBool::new(false)),
        #[cfg(target_os = "android")]
        discovery_started: AtomicBool::new(false),
    });
    let id = "seek-test";
    OPEN.lock().unwrap().insert(id.into(), transfer.clone());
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
    let sample = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../content/videos/dailydweebs.mp4");
    let data = std::fs::read(sample)?;
    let film = seed.path().join("movie.mp4");
    std::fs::write(&film, &data)?;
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
            listen_port_range: Some(20500..20600),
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
    if let Some(ffmpeg) = std::env::var_os("TOGATA_TEST_FFMPEG") {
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
            "FFmpeg failed to decode the local swarm"
        );
        assert_eq!(decoded.stdout.len(), 32 * 32 * 3);
    }
    command(json!({"op":"btKeep","stream":id}).to_string().as_bytes())?;
    command(json!({"op":"btClose","stream":id}).to_string().as_bytes())?;
    assert!(command(status.as_bytes()).is_err());
    assert!(RECENT.lock().unwrap().get(&torrent.info_hash()).is_some());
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
    assert!(manifest::validate(&bytes, Some(wrong), vec![], &safety::MediaSafety::new()?).is_err());
    server.stop().await;
    Ok(())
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
    let safety = safety::MediaSafety::new()?;
    let video = manifest::validate(
        &created.as_bytes()?,
        Some(created.info_hash()),
        vec![],
        &safety,
    )?;
    assert_eq!((video.name.as_str(), video.bytes), ("feature.mp4", 16384));
    assert!(manifest::validate_encoding(b"d1:ai1e1:ai2ee").is_err());
    Ok(())
}

#[tokio::test]
async fn rejects_unsafe_unicode_aliases_and_pure_v2_identity() -> Result<()> {
    use librqbit_bencode::{BencodeValue, ByteBuf, bencode_serialize_to_writer, dyn_from_bytes};

    let seed = tempfile::tempdir()?;
    std::fs::write(seed.path().join("feature.mp4"), [3; 16384])?;
    std::fs::write(seed.path().join("notes.txt"), [4; 1])?;
    let created = create_torrent(seed.path(), CreateTorrentOptions::default()).await?;
    let bytes = created.as_bytes()?;
    let safety = safety::MediaSafety::new()?;
    assert!(manifest::validate(&bytes, None, vec![], &safety).is_ok());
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
    let bad = manifest::validate(&invalid, None, vec![], &safety)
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
    let bad = manifest::validate(&invalid, None, vec![], &safety)
        .err()
        .expect("reserved Unicode name accepted");
    assert!(bad.to_string().contains("不安全"));
    let link = format!("magnet:?xt=urn:btmh:1220{}", "0".repeat(64));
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
        direct.id,
        "0000000000000000000000000000000000000000".parse::<Id20>()?
    );
    Ok(())
}

#[test]
fn only_public_compact_tracker_peers_are_accepted() -> Result<()> {
    let mut reply = b"d5:peers18:".to_vec();
    reply.extend([
        127, 0, 0, 1, 0x1a, 0xe1, 198, 18, 0, 1, 0x1a, 0xe1, 8, 8, 8, 8, 0x1a, 0xe1,
    ]);
    reply.push(b'e');
    assert_eq!(discovery::compact(&reply)?, vec!["8.8.8.8:6881".parse()?]);
    assert!(discovery::compact(b"d5:peers1:xe").is_err());
    Ok(())
}
