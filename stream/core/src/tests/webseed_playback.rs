use super::*;

// Exercise url-list through the FFI. Both ends share a piece with another
// file and there is no peer capable of filling the missing bytes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn directory_mirror_supplies_verified_head_and_tail_without_a_peer() -> Result<()> {
    let mirror = TcpListener::bind("127.0.0.1:0").await?;
    let source = webseed::test_source(mirror.local_addr()?);
    let base = source.url();
    let mut video: Vec<u8> = (0..(1 << 20) + 123).map(|i| (i % 251) as u8).collect();
    video[..16].copy_from_slice(b"\0\0\0\x10ftypisom\0\0\0\0");
    let files = [
        ("notes.srt", vec![1; 140]),
        ("movie.mp4", video.clone()),
        ("cover.jpg", vec![2; 331]),
    ];
    let mut raw = b"d4:infod5:filesl".to_vec();
    let mut joined = vec![];
    let mut routes = Router::new();
    for (name, data) in files {
        raw.extend(format!("d6:lengthi{}e4:pathl{}:{name}ee", data.len(), name.len()).bytes());
        joined.extend_from_slice(&data);
        let data = Arc::new(data);
        routes = routes.route(
            &format!("/film/{name}"),
            get(move |headers: HeaderMap| {
                let data = data.clone();
                async move {
                    let limits = headers[header::RANGE]
                        .to_str()
                        .unwrap()
                        .strip_prefix("bytes=")
                        .unwrap();
                    let (start, end) = limits.split_once('-').unwrap();
                    let (start, end) = (
                        start.parse::<usize>().unwrap(),
                        end.parse::<usize>().unwrap(),
                    );
                    (
                        StatusCode::PARTIAL_CONTENT,
                        [(
                            header::CONTENT_RANGE,
                            format!("bytes {start}-{end}/{}", data.len()),
                        )],
                        data[start..=end].to_vec(),
                    )
                }
            }),
        );
    }
    let hashes: Vec<_> = joined.chunks(65536).flat_map(crate::v2::sha1).collect();
    raw.extend(
        format!(
            "e4:name4:film12:piece lengthi65536e6:pieces{}:",
            hashes.len()
        )
        .bytes(),
    );
    raw.extend(hashes);
    raw.extend(format!("e8:url-list{}:{base}e", base.len()).bytes());
    let cache = tempfile::tempdir()?;
    let path = cache.path().join("film.torrent");
    std::fs::write(&path, raw)?;
    let server = tokio::spawn(serve_ranges(mirror, routes));
    // This test-only endpoint suppresses all public discovery.
    let silent = TcpListener::bind("127.0.0.1:0").await?;
    let open = ffi(json!({"op":"btOpen","input":path,"folder":cache.path(),
        "peer":silent.local_addr()?,"webSeed":true}));
    let id = open["stream"].as_str().context("open failed")?;
    let stats = || ffi(json!({"op":"btStats","stream":id}));
    let result = timeout(Duration::from_secs(12), async {
        let url = loop {
            let state = stats();
            ensure!(state["failure"].is_null(), "{state}");
            if let Some(url) = state["url"].as_str() {
                ensure!(state["headerReady"] == true);
                break url.to_owned();
            }
            tokio::time::sleep(Duration::from_millis(25)).await;
        };
        for offset in [0, video.len() - 8192] {
            let (head, bytes) = range(&url, &format!("{offset}-{}", offset + 8191)).await?;
            ensure!(head.starts_with("HTTP/1.1 206"));
            ensure!(bytes == video[offset..offset + 8192]);
        }
        Ok::<_, anyhow::Error>(stats())
    })
    .await;
    let state = result??;
    assert_eq!(ffi(json!({"op":"btKeep","stream":id})), json!({}));
    OPEN.lock().unwrap().get_mut(id).unwrap().network_changed();
    let stopped = stats();
    assert_eq!(stopped["failureCode"], "bt-network-changed");
    assert!(stopped["url"].is_null());
    assert_eq!(stopped["webSeedRate"], 0);
    assert_eq!(stopped["videoServedBytes"], state["videoServedBytes"]);
    assert!(ffi(json!({"op":"btKeep","stream":id}))["error"].is_string());
    server.abort();
    std::fs::remove_file(&path)?;
    timeout(Duration::from_secs(4), async {
        while cache.path().read_dir().unwrap().next().is_some() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .context("WebSeed cache not removed after network change")?;
    assert!(
        range(state["url"].as_str().unwrap(), "0-127")
            .await
            .is_err()
    );
    ffi(json!({"op":"btClose","stream":id}));
    assert_eq!(state["webSeedCount"], 1);
    assert!(state["webSeedAttempts"].as_u64().unwrap() >= 4);
    assert!(state["webSeedLastError"].is_null());
    assert!(state["webSeedBytes"].as_u64().unwrap() >= 65536);
    assert!(state["webSeedVerifiedBytes"].as_u64().unwrap() >= 65536);
    assert_eq!(state["webSeedRoute"], "direct");
    assert_eq!(state["payload"], 0);
    assert_eq!(state["videoServedBytes"], 16384);
    assert!(!state.to_string().contains(&base));
    Ok(())
}

// Opt-in network diagnostic. The exact public fixture is pinned and a
// silent local peer suppresses DHT and trackers, so only the mirror can win.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "uses the official Big Buck Bunny HTTPS WebSeed"]
async fn public_mirror_verified_head() -> Result<()> {
    let raw = std::fs::read(std::env::var_os("TOGATA_TEST_WEBSEED").context("missing torrent")?)?;
    ensure!(
        hex::encode(crate::v2::sha256(&raw))
            == "13b4241c2fc4c2be3806287895566c0f596b9716643f2e679fd1482bcc7ed449"
    );
    let cache = tempfile::tempdir()?;
    let path = cache.path().join("sample.torrent");
    std::fs::write(&path, raw)?;
    let silent = TcpListener::bind("127.0.0.1:0").await?;
    let open = ffi(json!({"op":"btOpen","input":path,"folder":cache.path(),
        "peer":silent.local_addr()?,"webSeed":true}));
    let id = open["stream"].as_str().context("open failed")?;
    let stats = || ffi(json!({"op":"btStats","stream":id}));
    let result = timeout(Duration::from_secs(24), async {
        loop {
            let state = stats();
            ensure!(state["failure"].is_null(), "opening failed");
            if let Some(url) = state["url"].as_str() {
                let (head, bytes) = range(url, "0-8191").await?;
                ensure!(head.starts_with("HTTP/1.1 206") && bytes.len() == 8192);
                ensure!(&bytes[4..8] == b"ftyp");
                break Ok::<_, anyhow::Error>(());
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    let state = stats();
    ffi(json!({"op":"btClose","stream":id}));
    for key in [
        "webSeedCount",
        "webSeedAttempts",
        "webSeedLastError",
        "webSeedRoute",
        "webSeedBytes",
        "webSeedVerifiedBytes",
        "payload",
        "videoServedBytes",
    ] {
        eprintln!("{key} = {}", state[key]);
    }
    result??;
    ensure!(state["webSeedVerifiedBytes"].as_u64().unwrap_or(0) >= 262144);
    ensure!(state["payload"] == 0 && state["videoServedBytes"] == 8192);
    Ok(())
}
