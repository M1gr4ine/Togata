use super::*;
use librqbit::Magnet;
use librqbit::{CreateTorrentOptions, create_torrent};
use tokio::io::AsyncWriteExt;

fn ffi(request: Value) -> Value {
    let json = CString::new(request.to_string()).unwrap();
    unsafe {
        let response = apple_bt_command(json.as_ptr());
        let parsed = serde_json::from_slice(CStr::from_ptr(response).to_bytes());
        apple_bt_free(response);
        parsed.unwrap()
    }
}

#[test]
fn seek_interrupts_only_the_captured_read() {
    let transfer = Arc::new(Transfer {
        stop: CancellationToken::new(),
        state: Mutex::new(json!({})),
        read: Mutex::default(),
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
        .join("../../../content/videos/dailydweebs.mp4");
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
    let open = json!({"op":"btOpen", "input":input,"peer":peer});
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
    command(json!({"op":"btClose","stream":id}).to_string().as_bytes())?;
    assert!(command(status.as_bytes()).is_err());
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
    let wrong = "magnet:?xt=urn:btih:0000000000000000000000000000000000000000";
    use base64::{Engine, engine::general_purpose::STANDARD};
    assert!(
        manifest::resolve(&server, wrong, Some(&STANDARD.encode(bytes)), None)
            .await
            .is_err()
    );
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
