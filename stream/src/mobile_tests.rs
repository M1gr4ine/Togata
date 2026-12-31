use reqwest::{Client, ResponseBuilderExt};
use tokio::net::TcpStream;
use tokio::sync::Notify;

use super::*;

static NETWORK_TEST: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[test]
fn segment_sampling_requires_a_known_complete_response_even_for_retimed_ts() {
    for (range, expected) in [
        ("bytes 0-3/4", true),
        ("bytes 0-3/*", false),
        ("bytes 0-3/5", false),
        ("bytes 1-4/5", false),
    ] {
        let mut incoming = response(
            Url::parse("https://cdn.example/a.ts").unwrap(),
            StatusCode::PARTIAL_CONTENT,
            "video/mp2t",
            "test",
        );
        incoming
            .headers
            .insert(header::CONTENT_RANGE, range.parse().unwrap());
        assert_eq!(whole_segment(&incoming), expected, "{range}");
    }
}

#[tokio::test]
async fn mobile_policy_covers_redirects_segments_and_non_playback_requests() -> Result<()> {
    let rules = serde_json::json!({
        "strict": false,
        "rules": {"cdn.example": "proxy", "forbidden.example": "block"}
    });
    let plan = crate::protection::Plan::mobile(Mode::Direct, Some(&rules))?;
    let player = Client::builder().no_proxy().build()?;
    for probe in [true, false] {
        let relay = open_relay(
            "https://entry.example/movie",
            true,
            probe,
            plan.clone(),
            |url, _, _, _, mode| async move {
                Ok(match url.host_str().unwrap() {
                    "entry.example" => {
                        assert_eq!(mode, Mode::Direct);
                        response(
                            url,
                            StatusCode::OK,
                            "application/vnd.apple.mpegurl",
                            "#EXTM3U\n#EXTINF:2,\nhttps://cdn.example/start.ts\n#EXT-X-ENDLIST\n",
                        )
                    }
                    "cdn.example" => {
                        assert_eq!(mode, Mode::Proxy);
                        redirect(url, "https://next.example/second.ts")
                    }
                    "next.example" => {
                        assert_eq!(mode, Mode::Proxy);
                        redirect(url, "https://forbidden.example/end.ts")
                    }
                    _ => panic!("blocked destination reached upstream"),
                })
            },
        )?;
        let playlist = player.get(&relay.url).send().await?.text().await?;
        let result = player.get(urls(&playlist)[0]).send().await?;
        assert_eq!(result.status(), StatusCode::BAD_GATEWAY);
        assert!(relay.had_policy_block());
        assert_eq!(relay.playback_failed(), !probe);
        assert_eq!(relay.policy_blocked(), !probe);
        relay.seek();
        assert!(!relay.policy_blocked());
        assert!(relay.had_policy_block());
    }
    Ok(())
}

#[tokio::test]
async fn fixed_proxy_preserves_system_constraints_on_redirects_and_blocks_forbidden_segments()
-> Result<()> {
    let rules = serde_json::json!({
        "strict": false, "proxy": "127.42.17.8:65535",
        "rules": {"cdn.example": "system", "blocked.example": "proxy"},
        "blocked": ["blocked.example"]
    });
    let plan = crate::protection::Plan::mobile(Mode::Auto, Some(&rules))?;
    let proxy = "127.42.17.8:65535".parse()?;
    let relay = open_relay(
        "https://entry.example/movie",
        true,
        false,
        plan,
        move |url, _, _, _, mode| async move {
            let host = url.host_str().unwrap();
            assert_eq!(
                mode,
                Mode::Fixed {
                    proxy,
                    check_system: host != "entry.example"
                }
            );
            Ok(match host {
                "entry.example" => response(
                    url,
                    StatusCode::OK,
                    "application/vnd.apple.mpegurl",
                    "#EXTM3U\n#EXTINF:2,\nhttps://cdn.example/a.ts\n#EXT-X-ENDLIST\n",
                ),
                "cdn.example" => redirect(url, "https://next.example/b.ts"),
                "next.example" => redirect(url, "https://blocked.example/c.ts"),
                _ => panic!("forbidden segment reached upstream"),
            })
        },
    )?;
    let player = Client::builder().no_proxy().build()?;
    let playlist = player
        .get(&relay.url)
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let result = player.get(urls(&playlist)[0]).send().await?;
    assert_eq!(result.status(), StatusCode::BAD_GATEWAY);
    assert!(relay.policy_blocked());
    Ok(())
}

#[tokio::test]
async fn mobile_strict_applies_to_files_and_cannot_pass_a_blocked_entry() -> Result<()> {
    let rules = serde_json::json!({"strict": true, "rules": {"forbidden.example": "block"}});
    let plan = crate::protection::Plan::mobile(Mode::Direct, Some(&rules))?;
    let relay = open_relay(
        "https://entry.example/video.mp4",
        false,
        false,
        plan.clone(),
        |url, _, _, _, mode| async move {
            assert_eq!(mode, Mode::Proxy);
            Ok(redirect(url, "https://forbidden.example/moved.mp4"))
        },
    )?;
    let player = Client::builder().no_proxy().build()?;
    assert_eq!(
        player.get(&relay.url).send().await?.status(),
        StatusCode::BAD_GATEWAY
    );
    assert!(relay.had_policy_block());
    let rejected = open_with_policy(
        "https://forbidden.example/bad.mp4",
        false,
        true,
        "auto",
        Some(&rules),
    );
    assert!(matches!(rejected, Err(e) if e.is::<net::PolicyBlocked>()));
    Ok(())
}

#[cfg(windows)]
#[tokio::test]
#[ignore = "Contacts only the three built-in HTTPS endpoints, without torrent identifiers"]
async fn tracker_tls_check_without_announce() {
    for endpoint in HTTPS_TRACKERS {
        assert!(!endpoint.contains('?'));
        let url = Url::parse(&format!("{endpoint}?")).unwrap();
        let clients = tracker_clients().unwrap();
        let route = clients.resolve(&url, true).await.unwrap();
        let client = clients.client(&url, route).unwrap();
        let response = client.head(endpoint).timeout(Duration::from_secs(6)).send().await;
        let host = Url::parse(endpoint).unwrap();
        println!("{} {:?}", host.host_str().unwrap(), response.as_ref().map(|r| r.status()).ok());
        assert!(response.is_ok(), "Tracker TLS check failed");
    }
}

fn response(url: Url, status: StatusCode, mime: &str, body: impl Into<Bytes>) -> Incoming {
    let bytes = body.into();
    reqwest::Response::from(
        http::Response::builder()
            .url(url)
            .status(status)
            .header(header::CONTENT_TYPE, mime)
            .header(header::CONTENT_LENGTH, bytes.len())
            .body(bytes)
            .unwrap(),
    )
    .into()
}

async fn playlist_fixture(url: Url, method: Method, range: Option<String>) -> Result<Incoming> {
    assert_eq!(method, Method::GET);
    let result = match url.path() {
        "/start" => redirect(url, "https://cdn.example/hls/master?ticket=master-secret"),
        "/hls/master" => {
            assert_eq!(url.query(), Some("ticket=master-secret"));
            response(
                url,
                StatusCode::OK,
                "application/vnd.apple.mpegurl",
                "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"sound\",NAME=\"audio, original\",URI=\"tracks/audio\"\n\
                 #EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=10000,AUDIO=\"sound\"\ntracks/video?ticket=source-secret\n",
            )
        }
        "/hls/tracks/video" => {
            assert_eq!(url.query(), Some("ticket=source-secret"));
            response(
                url,
                StatusCode::OK,
                "application/vnd.apple.mpegurl",
                "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MAP:URI=\"../init.mp4?ticket=private\",BYTERANGE=\"8@0\"\n\
                 #EXT-X-KEY:METHOD=AES-128,URI=\"https://key.example/movie.key\"\n\
                 #EXTINF:4.0,https://do.not.expose.example/\n#EXT-X-BYTERANGE:16@8\nseg.m4s\n#EXT-X-ENDLIST\n",
            )
        }
        "/hls/tracks/audio" => response(
            url,
            StatusCode::OK,
            "application/vnd.apple.mpegurl",
            "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\naudio.aac\n#EXT-X-ENDLIST\n",
        ),
        "/hls/init.mp4" => {
            assert_eq!(url.query(), Some("ticket=private"));
            assert_eq!(range.as_deref(), Some("bytes=0-7"));
            reqwest::Response::from(
                http::Response::builder()
                    .url(url)
                    .status(StatusCode::PARTIAL_CONTENT)
                    .header(header::CONTENT_TYPE, "video/mp4")
                    .header(header::CONTENT_RANGE, "bytes 0-7/64")
                    .header(header::CONTENT_LENGTH, 8)
                    .body("12345678")
                    .unwrap(),
            )
            .into()
        }
        "/movie.key" => {
            assert_eq!(url.host_str(), Some("key.example"));
            response(
                url,
                StatusCode::OK,
                "application/octet-stream",
                "0123456789abcdef",
            )
        }
        "/hls/tracks/seg.m4s" => response(url, StatusCode::OK, "video/mp4", "segment payload"),
        _ => panic!("unexpected resource route"),
    };
    Ok(result)
}

#[test]
fn legacy_program_id_is_only_a_numeric_variant_attribute() {
    for tag in [
        "#EXT-X-STREAM-INF:PROGRAM-ID=\"https://example.org\",BANDWIDTH=10000",
        "#EXT-X-STREAM-INF:PROGRAM-ID=1,UNKNOWN=2,BANDWIDTH=10000",
        "#EXT-X-MEDIA:TYPE=AUDIO,PROGRAM-ID=1",
    ] {
        let input = format!("#EXTM3U\n{tag}\nvideo.m3u8\n");
        assert!(hls::rewrite(input.as_bytes(), false, |_, _, _| Ok("local".into())).is_err());
    }
}

#[test]
fn movie_probe_rejects_live_windows_without_disabling_live_playback() {
    let live = b"#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nsegment.ts\n";
    let rewrite = |probe| hls::rewrite(live, probe, |_, _, _| Ok("local.ts".into()));
    assert!(rewrite(true).is_err());
    assert!(!rewrite(false).unwrap().1);
}

#[test]
fn media_durations_skip_initialization_keys_and_byte_ranges() -> Result<()> {
    let manifest = b"#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n\
        #EXT-X-KEY:METHOD=AES-128,URI=\"movie.key\"\n\
        #EXTINF:3.625,\npart.m4s\n\
        #EXTINF:4,\n#EXT-X-BYTERANGE:4@0\nnext.m4s\n\
        #EXTINF:2,\nlast.m4s\n#EXT-X-ENDLIST\n";
    let mut durations = Vec::new();
    let (_, regular) = hls::rewrite(manifest, false, |reference, _, duration| {
        durations.push((
            reference.to_owned(),
            duration.map(|value| value.as_secs_f64()),
        ));
        Ok("local".to_owned())
    })?;
    assert_eq!(
        durations,
        vec![
            ("init.mp4".to_owned(), None),
            ("movie.key".to_owned(), None),
            ("part.m4s".to_owned(), Some(3.625)),
            ("next.m4s".to_owned(), None),
            ("last.m4s".to_owned(), Some(2.0)),
        ]
    );
    assert!(!regular);
    Ok(())
}

fn redirect(url: Url, target: &str) -> Incoming {
    reqwest::Response::from(
        http::Response::builder()
            .url(url)
            .status(StatusCode::FOUND)
            .header(header::LOCATION, target)
            .body("")
            .unwrap(),
    )
    .into()
}

fn urls(playlist: &str) -> Vec<&str> {
    playlist
        .split(['\n', '"'])
        .filter(|field| field.starts_with("http://"))
        .collect()
}

#[tokio::test]
async fn probe_and_playback_keep_the_movie_in_order_across_moving_inserts() -> Result<()> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static REQUESTS: AtomicUsize = AtomicUsize::new(0);
    const HEADER: &str = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n\
        #EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MEDIA-SEQUENCE:0\n";
    const MOVIE: &str = "#EXT-X-KEY:METHOD=AES-128,URI=\"film.key\"\n";
    const INSERT: &str = "#EXT-X-DISCONTINUITY\n#EXT-X-KEY:METHOD=NONE\n\
        #EXTINF:5,\nhttps://clips.example/one.ts\n#EXTINF:2.5,\nhttps://clips.example/two.ts\n";
    const A: &str = "#EXTINF:4,\na.ts\n";
    const B: &str = "#EXTINF:3.5,\nb.ts\n";
    const C: &str = "#EXTINF:2,\nc.ts\n";
    // The second GET asserts a cached playlist. A network switch intentionally invalidates it.
    let _network = NETWORK_TEST.lock().await;
    let player = Client::builder().no_proxy().build()?;
    let movie = "https://film.example/index.m3u8";
    let read = async |url: &str,
                      probe: bool,
                      edit: fn(String) -> String|
           -> Result<(String, Vec<String>)> {
        REQUESTS.store(0, Ordering::SeqCst);
        let relay = open_with(url, true, probe, move |url, _, _| {
            let data = if url.path() == "/index.m3u8" {
                let splice = format!("{INSERT}#EXT-X-DISCONTINUITY\n{MOVIE}");
                let initial = REQUESTS.fetch_add(1, Ordering::SeqCst) == 0;
                let middle = if probe == initial || url.host_str() == Some("fixed.example") {
                    format!("{splice}{B}")
                } else {
                    format!("{B}{splice}")
                };
                let mut output = edit(format!(
                    "{HEADER}{MOVIE}{A}{middle}{C}{INSERT}#EXT-X-ENDLIST\n"
                ));
                if !initial {
                    match url.host_str().unwrap() {
                        "changed.example" => output = output.replace("b.ts", "another.ts"),
                        "longer.example" => output = output.replace("#EXTINF:5,", "#EXTINF:6,"),
                        "extra.example" => output = output.replace(B, &format!("{B}{splice}")),
                        _ => output = output.replace("clips.example", "rotation.example"),
                    }
                }
                output
            } else {
                url.path().to_owned()
            };
            async move {
                Ok(response(
                    url,
                    StatusCode::OK,
                    "application/octet-stream",
                    data,
                ))
            }
        })?;
        let text = player
            .get(&relay.url)
            .send()
            .await?
            .error_for_status()?
            .text()
            .await?;
        if REQUESTS.load(Ordering::SeqCst) == 2 {
            assert_eq!(player.get(&relay.url).send().await?.text().await?, text);
            assert_eq!(REQUESTS.load(Ordering::SeqCst), 2);
        }
        let mut parts = Vec::new();
        for link in urls(&text).into_iter().filter(|link| link.ends_with(".ts")) {
            parts.push(
                player
                    .get(link)
                    .send()
                    .await?
                    .error_for_status()?
                    .text()
                    .await?,
            );
        }
        Ok((text, parts))
    };
    for probe in [true, false] {
        let (text, parts) = read(movie, probe, std::convert::identity).await?;
        assert_eq!(parts, ["/a.ts", "/b.ts", "/c.ts"]);
        assert_eq!(text.matches("#EXT-X-KEY:").count(), 1);
        assert!(text.contains("METHOD=AES-128,URI=\"http://127.0.0.1:"));
        assert!(text.ends_with("#EXT-X-ENDLIST\n"));
        assert!(!text.contains("DISCONTINUITY"));
        assert_eq!(
            text.lines()
                .filter(|line| line.starts_with("#EXTINF"))
                .collect::<Vec<_>>(),
            ["#EXTINF:4,", "#EXTINF:3.5,", "#EXTINF:2,"]
        );
    }

    let (_, parts) = read("https://other.example/index.m3u8", false, |s| {
        s.replace(MOVIE, "")
            .replace("clips.example", "other.example")
    })
    .await?;
    assert_eq!(parts, ["/a.ts", "/b.ts", "/c.ts"]);

    let variants: [fn(String) -> String; 6] = [
        |s| s.replacen("one.ts", "other.ts", 1),
        |s| s.replace("#EXTINF:5,", "#EXTINF:29,"),
        |s| s.replace("#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-MEDIA-SEQUENCE:20"),
        |s| s.replacen("film.key", "different.key", 1),
        |s| s.replace("#EXT-X-ENDLIST\n", ""),
        |s| s.replace("METHOD=AES-128", "METHOD=AES-128,IV=0x01"),
    ];
    for edit in variants {
        let (text, parts) = read(movie, false, edit).await?;
        assert_eq!(parts.len(), 7);
        assert_eq!(text.matches("#EXT-X-DISCONTINUITY").count(), 3);
    }
    for host in ["fixed", "changed", "longer", "extra"] {
        let (_, parts) = read(
            &format!("https://{host}.example/index.m3u8"),
            false,
            std::convert::identity,
        )
        .await?;
        assert_eq!(parts.len(), 7);
    }
    let (_, parts) = read(movie, false, |s| {
        s.replace(&format!("{INSERT}#EXT-X-DISCONTINUITY\n{MOVIE}"), "")
    })
    .await?;
    assert_eq!(parts, ["/a.ts", "/b.ts", "/c.ts", "/one.ts", "/two.ts"]);
    Ok(())
}

#[tokio::test]
async fn seek_into_restarted_ts_uses_the_occurrence_on_the_movie_clock() -> Result<()> {
    use crate::transport::tests::packet;
    let relay = open_with(
        "https://origin.example/index.m3u8",
        true,
        false,
        |url, _, range| async move {
            let data = match url.path() {
                "/index.m3u8" => {
                    b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=10000\nmovie.m3u8\n".to_vec()
                }
                "/movie.m3u8" => b"#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nfirst.ts\n\
                #EXT-X-DISCONTINUITY\n#EXTINF:2,\nrepeat.ts\n\
                #EXT-X-DISCONTINUITY\n#EXTINF:6,\nsecond.ts\n#EXTINF:6,\nthird.ts\n\
                #EXT-X-DISCONTINUITY\n#EXTINF:2,\nrepeat.ts\n#EXT-X-ENDLIST\n"
                    .to_vec(),
                path => {
                    assert!(range.is_none());
                    let time = match path {
                        "/first.ts" => 135_000,
                        "/third.ts" => 90_000 * 7,
                        _ => 90_000,
                    };
                    [
                        packet(0xe0, time, 8),
                        packet(0xc0, time - 1800, 8),
                        packet(0xe0, time + 3600, 8),
                    ]
                    .concat()
                }
            };
            let mut result = response(url, StatusCode::OK, "application/octet-stream", data);
            if result.url.path() == "/repeat.ts" {
                result.headers.remove(header::CONTENT_LENGTH);
            }
            Ok(result)
        },
    )?;
    let player = Client::builder().no_proxy().build()?;
    let master = player.get(&relay.url).send().await?.text().await?;
    let playlist = player.get(urls(&master)[0]).send().await?.text().await?;
    let links = urls(&playlist);
    assert_eq!(playlist.matches("#EXT-X-DISCONTINUITY").count(), 3);
    // Resume in mid-group without loading any previous segment, then cross
    // the same boundaries in both directions, including the duplicated URI.
    for (index, seconds) in [(3, 14), (1, 6), (4, 20), (2, 8), (0, 0)] {
        let expected = 135_000 + seconds * 90_000;
        let bytes = player
            .get(links[index])
            .send()
            .await?
            .error_for_status()?
            .bytes()
            .await?;
        assert_eq!(
            bytes.as_ref(),
            [
                packet(0xe0, expected, 8),
                packet(0xc0, expected - 1800, 8),
                packet(0xe0, expected + 3600, 8)
            ]
            .concat()
        );
        let partial = player
            .get(links[index])
            .header(header::RANGE, "bytes=22-213")
            .send()
            .await?;
        assert_eq!(partial.status(), StatusCode::PARTIAL_CONTENT);
        assert_eq!(partial.bytes().await?, bytes.slice(22..214));
    }
    Ok(())
}

#[tokio::test]
async fn automatic_vod_looks_ahead_without_holding_the_current_body_or_repeating_a_request()
-> Result<()> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let _network = NETWORK_TEST.lock().await;
    static NEXT: Notify = Notify::const_new();
    static NEXT_REQUESTS: AtomicUsize = AtomicUsize::new(0);
    static REDIRECT_REQUESTS: AtomicUsize = AtomicUsize::new(0);
    let origin = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let address = origin.local_addr()?;
    let (complete, tail) = oneshot::channel();
    let server = tokio::spawn(async move {
        let (mut socket, _) = origin.accept().await?;
        let mut request = [0u8; 1024];
        let mut len = 0;
        while !request[..len].ends_with(b"\r\n\r\n") {
            let read = socket.read(&mut request[len..]).await?;
            ensure!(read != 0, "incomplete first segment request");
            len += read;
        }
        assert!(
            String::from_utf8_lossy(&request[..len])
                .to_ascii_lowercase()
                .contains("range: bytes=0-")
        );
        socket
            .write_all(
                b"HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp2t\r\n\
            Content-Length: 24\r\nContent-Range: bytes 0-23/24\r\nConnection: close\r\n\r\n\
            first-chunk!",
            )
            .await?;
        tail.await?;
        socket.write_all(b"second-chunk").await?;
        Ok::<_, anyhow::Error>(())
    });
    let client = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(4))
        .build()?;
    let relay = open_relay(
        "https://entry.example/movie",
        true,
        false,
        Mode::Auto,
        move |url, method, range, _, _| async move {
            assert_eq!(method, Method::GET);
            Ok(match url.path() {
                "/movie" => response(
                    url,
                    StatusCode::OK,
                    "application/vnd.apple.mpegurl",
                    "#EXTM3U\n#EXTINF:2,\none.ts\n#EXTINF:2,\ntwo.ts\n#EXTINF:2,\nthree.ts\n#EXT-X-ENDLIST\n",
                ),
                "/one.ts" => {
                    let mut received: Incoming = Client::builder()
                        .no_proxy()
                        .build()?
                        .get(format!("http://{address}/first"))
                        .header(header::RANGE, range.context("missing Range")?)
                        .send()
                        .await?
                        .into();
                    received.url = url;
                    received
                }
                "/two.ts" => {
                    assert_eq!(range.as_deref(), Some("bytes=0-"));
                    NEXT_REQUESTS.fetch_add(1, Ordering::Relaxed);
                    NEXT.notify_one();
                    redirect(url, "https://cdn.example/segment.ts")
                }
                "/segment.ts" => {
                    assert_eq!(url.host_str(), Some("cdn.example"));
                    REDIRECT_REQUESTS.fetch_add(1, Ordering::Relaxed);
                    response(
                        url,
                        StatusCode::OK,
                        "video/mp2t",
                        "next complete TS payload",
                    )
                }
                _ => panic!("unexpected fixture path"),
            })
        },
    )?;
    relay.set_prefetch(true);
    let manifest = client
        .get(&relay.url)
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let links = urls(&manifest);
    let mut first = client
        .get(links[0])
        .header(header::RANGE, "bytes=0-")
        .send()
        .await?
        .error_for_status()?;
    assert_eq!(first.chunk().await?.unwrap(), "first-chunk!");
    tokio::time::timeout(Duration::from_secs(2), NEXT.notified()).await?;
    assert_eq!(REDIRECT_REQUESTS.load(Ordering::Relaxed), 0);
    assert!(complete.send(()).is_ok());
    assert_eq!(first.bytes().await?, "second-chunk");
    assert_eq!(
        client
            .get(links[1])
            .header(header::RANGE, "bytes=0-")
            .send()
            .await?
            .error_for_status()?
            .bytes()
            .await?,
        "next complete TS payload"
    );
    assert_eq!(NEXT_REQUESTS.load(Ordering::Relaxed), 1);
    assert_eq!(REDIRECT_REQUESTS.load(Ordering::Relaxed), 1);
    assert!(relay.prefetch.lock().unwrap().pending.is_none());
    server.await??;
    Ok(())
}

#[tokio::test]
async fn decoder_pressure_bounds_one_segment_lookahead_and_resets_on_seek_or_network() -> Result<()>
{
    let _network = NETWORK_TEST.lock().await;
    let relay = open_relay(
        "https://entry.example/movie",
        true,
        false,
        Mode::Auto,
        |url, _, _, _, _| async move {
            Ok(match url.path() {
                "/movie" => response(
                    url,
                    StatusCode::OK,
                    "application/vnd.apple.mpegurl",
                    "#EXTM3U\n#EXTINF:2,\none.ts\n#EXTINF:2,\ntwo.ts\n#EXT-X-ENDLIST\n",
                ),
                _ => response(url, StatusCode::OK, "video/mp2t", "complete TS payload"),
            })
        },
    )?;
    let player = Client::builder().no_proxy().build()?;
    let manifest = player.get(&relay.url).send().await?.text().await?;
    let links = urls(&manifest);
    relay.set_prefetch(true);
    for (seconds, speed, expected) in [
        (12.0, 1.0, false),
        (9.0, 1.0, false),
        (9.0, 2.0, true),
        (9.0, 1.0, true),
        (3.0, 0.0, false),
        (2.0, 1.0, true),
    ] {
        relay.buffer(seconds, speed)?;
        player
            .get(links[0])
            .send()
            .await?
            .error_for_status()?
            .bytes()
            .await?;
        let state = relay.prefetch.lock().unwrap();
        assert_eq!(state.pending.is_some(), expected);
        if let Some(pending) = &state.pending {
            assert_eq!(pending.url.path(), "/two.ts");
        }
    }
    relay.seek();
    assert!(relay.prefetch.lock().unwrap().pending.is_none());
    assert!(relay.prefetch.lock().unwrap().buffer.is_none());
    relay.buffer(8.0, 1.0)?;
    network_changed();
    assert!(
        relay
            .prefetch
            .lock()
            .unwrap()
            .sample(*NETWORK_GENERATION.borrow())
            .is_none()
    );
    Ok(())
}

#[tokio::test]
async fn foreground_requests_bypass_cancelled_and_failed_prefetches() -> Result<()> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let _network = NETWORK_TEST.lock().await;
    static STARTED: Notify = Notify::const_new();
    static CANCELLED: Notify = Notify::const_new();
    static ATTEMPTS: AtomicUsize = AtomicUsize::new(0);

    struct TrackCancel;
    impl Drop for TrackCancel {
        fn drop(&mut self) {
            CANCELLED.notify_one();
        }
    }

    let client = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(4))
        .build()?;
    let relay = open_relay(
        "https://entry.example/movie",
        true,
        false,
        Mode::Auto,
        |url, method, range, _, _| async move {
            assert_eq!(method, Method::GET);
            Ok(match (url.path(), range.as_deref()) {
                ("/movie", None) => response(
                    url,
                    StatusCode::OK,
                    "application/vnd.apple.mpegurl",
                    "#EXTM3U\n#EXTINF:2,\none.ts\n#EXTINF:2,\ntwo.ts\n#EXT-X-ENDLIST\n",
                ),
                ("/one.ts", None) => response(
                    url,
                    StatusCode::OK,
                    "video/mp2t",
                    "first complete TS payload",
                ),
                ("/two.ts", None) => {
                    STARTED.notify_one();
                    match ATTEMPTS.fetch_add(1, Ordering::Relaxed) {
                        0 | 1 | 4 => {
                            let _cancelled = TrackCancel;
                            return std::future::pending().await;
                        }
                        2 => response(url, StatusCode::SERVICE_UNAVAILABLE, "text/plain", "busy"),
                        3 | 5 => response(url, StatusCode::OK, "video/mp2t", "second complete TS payload"),
                        _ => panic!("unexpected duplicate request"),
                    }
                }
                ("/two.ts", Some("bytes=4-")) => response(
                    url,
                    StatusCode::OK,
                    "video/mp2t",
                    "second complete TS payload",
                ),
                _ => panic!("unexpected fixture request"),
            })
        },
    )?;
    let manifest = client
        .get(&relay.url)
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    let links = urls(&manifest);
    let first = || client.get(links[0]).send();
    let second = || {
        client
            .get(links[1])
            .header(header::RANGE, "bytes=4-")
            .send()
    };
    first().await?.error_for_status()?.bytes().await?;
    assert!(
        tokio::time::timeout(Duration::from_millis(50), STARTED.notified())
            .await
            .is_err()
    );

    relay.set_prefetch(true);
    first().await?.error_for_status()?.bytes().await?;
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified()).await?;
    relay.set_prefetch(true);
    tokio::time::timeout(Duration::from_secs(2), CANCELLED.notified()).await?;

    first().await?.error_for_status()?.bytes().await?;
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified()).await?;
    assert_eq!(
        second().await?.error_for_status()?.bytes().await?,
        "second complete TS payload"
    );
    tokio::time::timeout(Duration::from_secs(2), CANCELLED.notified()).await?;

    first().await?.error_for_status()?.bytes().await?;
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified()).await?;
    let ordinary = || client.get(links[1]).send();
    assert_eq!(ordinary().await?.error_for_status()?.bytes().await?, "second complete TS payload");
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified()).await?;
    assert_eq!(ATTEMPTS.load(Ordering::Relaxed), 4);

    first().await?.error_for_status()?.bytes().await?;
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified()).await?;
    let mut consuming = Box::pin(ordinary());
    tokio::select! {
        result = &mut consuming => panic!("request completed before the network change: {result:?}"),
        claimed = tokio::time::timeout(Duration::from_secs(2), async {
            while relay.prefetch.lock().unwrap().pending.is_some() {
                tokio::task::yield_now().await;
            }
        }) => claimed?,
    }
    network_changed();
    tokio::time::timeout(Duration::from_secs(2), CANCELLED.notified()).await?;
    assert_eq!(consuming.await?.error_for_status()?.bytes().await?, "second complete TS payload");
    assert_eq!(ATTEMPTS.load(Ordering::Relaxed), 6);
    assert!(!relay.playback_failed());
    Ok(())
}

#[tokio::test]
async fn only_a_range_probe_past_the_segment_end_can_return_416_without_a_fault() -> Result<()> {
    let relay = open_with(
        "https://entry.example/video",
        true,
        false,
        |url, _, _| async move {
            if url.path() == "/video" {
                return Ok(response(
                    url,
                    StatusCode::OK,
                    "application/vnd.apple.mpegurl",
                    "#EXTM3U\n#EXTINF:2,\npart.ts\n#EXTINF:2,\nempty.ts\n#EXT-X-ENDLIST\n",
                ));
            }
            let size = if url.path() == "/empty.ts" { 0 } else { 16 };
            Ok(reqwest::Response::from(
                http::Response::builder()
                    .url(url)
                    .status(StatusCode::RANGE_NOT_SATISFIABLE)
                    .header(header::CONTENT_RANGE, format!("bytes */{size}"))
                    .body("")
                    .unwrap(),
            )
            .into())
        },
    )?;
    let client = Client::builder().no_proxy().build()?;
    let manifest = client.get(&relay.url).send().await?.text().await?;
    let links = urls(&manifest);
    for (segment, range, failed) in [
        (0, "bytes=16-", false),
        (0, "bytes=32-", false),
        (0, "bytes=0-", true),
        (0, "bytes=15-15", true),
        (0, "bytes=-1", true),
        (1, "bytes=0-", true),
    ] {
        relay.seek();
        let result = client
            .get(links[segment])
            .header(header::RANGE, range)
            .send()
            .await?;
        assert_eq!(result.status(), StatusCode::RANGE_NOT_SATISFIABLE);
        assert_eq!(relay.playback_failed(), failed, "{segment}: {range}");
    }
    Ok(())
}

#[tokio::test]
async fn decoder_segment_failure_survives_the_next_get_but_not_a_seek() -> Result<()> {
    static STARTED: Notify = Notify::const_new();
    static RELEASE: Notify = Notify::const_new();
    let relay = open_with(
        "https://entry.example/master",
        true,
        false,
        |url, _, _| async move {
            let playlist = "application/vnd.apple.mpegurl";
            Ok(match url.path() {
                "/master" => response(
                    url,
                    StatusCode::OK,
                    playlist,
                    "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"cc\",NAME=\"CC\",URI=\"sub\"\n\
                     #EXT-X-STREAM-INF:BANDWIDTH=1000,SUBTITLES=\"cc\"\nvideo\n",
                ),
                "/sub" => response(
                    url,
                    StatusCode::OK,
                    playlist,
                    "#EXTM3U\n#EXTINF:2,\nbad\n#EXT-X-ENDLIST\n",
                ),
                "/video" => response(
                    url,
                    StatusCode::OK,
                    playlist,
                    "#EXTM3U\n#EXTINF:2,\nslow\n#EXTINF:2,\nbad\n#EXTINF:2,\ngood\n\
                     #EXTINF:2,\nempty\n#EXTINF:2,\nshort\n#EXT-X-ENDLIST\n",
                ),
                "/good" => response(url, StatusCode::OK, "video/mp2t", "complete payload"),
                "/empty" => response(url, StatusCode::OK, "video/mp2t", ""),
                "/short" => reqwest::Response::from(
                    http::Response::builder()
                        .url(url)
                        .status(StatusCode::OK)
                        .header(header::CONTENT_TYPE, "video/mp2t")
                        .header(header::CONTENT_LENGTH, 512)
                        .body("truncated payload")
                        .unwrap(),
                )
                .into(),
                "/slow" => {
                    STARTED.notify_one();
                    RELEASE.notified().await;
                    return Err(anyhow!("stale request"));
                }
                "/bad" => response(url, StatusCode::BAD_GATEWAY, "text/plain", "upstream"),
                _ => panic!("unexpected fixture path"),
            })
        },
    )?;
    let client = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(4))
        .build()?;
    let master = client.get(&relay.url).send().await?.text().await?;
    let tracks = urls(&master);
    let sub = client.get(tracks[0]).send().await?.text().await?;
    let video = client.get(tracks[1]).send().await?.text().await?;
    let links = urls(&video);
    assert_eq!(client.get(urls(&sub)[0]).send().await?.status(), 502);
    assert_eq!(client.head(links[1]).send().await?.status(), 502);
    assert!(!relay.playback_failed());
    let stale = tokio::spawn(client.get(links[0]).send());
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified()).await?;
    relay.seek();
    RELEASE.notify_one();
    assert_eq!(stale.await??.status(), 502);
    assert!(!relay.playback_failed());
    assert_eq!(client.get(links[1]).send().await?.status(), 502);
    assert_eq!(
        client.get(links[2]).send().await?.bytes().await?,
        "complete payload"
    );
    assert!(relay.playback_failed());
    relay.seek();
    assert!(!relay.playback_failed());
    assert_eq!(client.get(links[3]).send().await?.status(), 502);
    assert!(relay.playback_failed());
    relay.seek();
    assert!(client.get(links[4]).send().await?.bytes().await.is_err());
    assert!(relay.playback_failed());
    Ok(())
}

#[tokio::test]
async fn redirects_final_base_and_rewrites_master_media_subresources_and_player_ranges()
-> Result<()> {
    let relay = open_with("https://entry.example/start", true, true, playlist_fixture)?;
    let player = Client::builder().no_proxy().build()?;
    let master = player
        .get(&relay.url)
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    assert!(master.contains("NAME=\"audio, original\""));
    assert!(master.contains("#EXT-X-STREAM-INF:AUDIO=\"sound\",BANDWIDTH=10000\n"));
    assert!(!master.contains("secret"));
    let master_links = urls(&master);
    assert_eq!(master_links.len(), 2);
    let hostname = Url::parse(&relay.url)?;
    for link in &master_links {
        assert_eq!(Url::parse(link)?.authority(), hostname.authority());
        assert!(link.ends_with(".m3u8"));
    }

    let audio = player
        .get(master_links[0])
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    assert!(urls(&audio)[0].ends_with(".aac"));
    let video = player
        .get(master_links[1])
        .send()
        .await?
        .error_for_status()?
        .text()
        .await?;
    assert!(video.contains("#EXT-X-BYTERANGE:16@8"));
    assert!(!video.contains("do.not.expose.example") && !video.contains("private"));
    let links = urls(&video);
    assert_eq!(links.len(), 3);
    for link in &links {
        assert_eq!(Url::parse(link)?.authority(), hostname.authority());
    }
    let init = player
        .get(links[0])
        .header(header::RANGE, "bytes=0-7")
        .send()
        .await?;
    assert_eq!(init.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(init.headers()[header::CONTENT_RANGE], "bytes 0-7/64");
    assert_eq!(init.bytes().await?, "12345678");
    assert_eq!(
        player.get(links[1]).send().await?.bytes().await?,
        "0123456789abcdef"
    );
    assert_eq!(
        player.get(links[2]).send().await?.bytes().await?,
        "segment payload"
    );

    let head = player.head(&relay.url).send().await?;
    assert_eq!(
        head.headers()[header::CONTENT_LENGTH]
            .to_str()?
            .parse::<usize>()?,
        master.len()
    );
    assert!(head.bytes().await?.is_empty());
    let prefix = player
        .get(&relay.url)
        .header(header::RANGE, "bytes=0-6")
        .send()
        .await?;
    assert_eq!(prefix.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(prefix.bytes().await?, "#EXTM3U");
    Ok(())
}

#[tokio::test]
async fn rejects_unsafe_manifest_references_and_unrewritten_manifests_disguised_as_media()
-> Result<()> {
    async fn unsafe_source(url: Url, _: Method, _: Option<String>) -> Result<Incoming> {
        if url.path() == "/private-redirect" {
            assert_eq!(url.host_str(), Some("entry.example"));
            return Ok(redirect(url, "https://127.0.0.1/private"));
        }
        let (mime, data) = match url.path() {
            "/private" => (
                "application/vnd.apple.mpegurl",
                "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"https://127.0.0.1/guess\"\n".to_owned(),
            ),
            "/unknown" => (
                "application/vnd.apple.mpegurl",
                "#EXTM3U\n#EXT-X-SESSION-DATA:URI=\"https://public.example/item\"\n".to_owned(),
            ),
            "/forged" => (
                "video/mp4",
                "#EXTM3U\nhttps://public.example/rewrite-me\n".to_owned(),
            ),
            "/oversized" => ("application/vnd.apple.mpegurl", "x".repeat(hls::LIMIT + 1)),
            _ => panic!("unexpected resource route"),
        };
        Ok(response(url, StatusCode::OK, mime, data))
    }
    let player = Client::builder().no_proxy().build()?;
    for (path, hls) in [
        ("private", true),
        ("private-redirect", true),
        ("unknown", true),
        ("forged", false),
        ("oversized", true),
    ] {
        let relay = open_with(
            &format!("https://entry.example/{path}"),
            hls,
            false,
            unsafe_source,
        )?;
        let rejected = player.get(&relay.url).send().await?;
        assert_eq!(rejected.status(), StatusCode::BAD_GATEWAY);
        assert!(rejected.bytes().await?.is_empty());
        let blocked = matches!(path, "private" | "private-redirect");
        assert_eq!(relay.policy_blocked(), blocked);
        assert_eq!(relay.playback_failed(), blocked);
        relay.seek();
        assert!(!relay.policy_blocked());
    }
    Ok(())
}

#[tokio::test]
async fn probe_reports_the_failed_stage_without_exposing_upstream_details() -> Result<()> {
    async fn source(url: Url, _: Method, _: Option<String>) -> Result<Incoming> {
        match url.path() {
            "/master" => Ok(response(
                url,
                StatusCode::OK,
                "application/vnd.apple.mpegurl",
                "#EXTM3U\n#EXTINF:2,\npart.ts?ticket=secret\n#EXT-X-ENDLIST\n",
            )),
            "/part.ts" => Ok(response(url, StatusCode::BAD_GATEWAY, "text/html", "secret")),
            "/fake" => Err(net::FakeIpError.into()),
            _ => Err(anyhow!("private failure with secret")),
        }
    }
    let player = Client::builder().no_proxy().build()?;
    let relay = open_with("https://entry.example/master", true, true, source)?;
    let master = player.get(&relay.url).send().await?.text().await?;
    assert_eq!(relay.probe_issue(), None);
    let part = player.get(urls(&master)[0]).send().await?;
    assert_eq!(part.status(), StatusCode::BAD_GATEWAY);
    assert_eq!(relay.probe_issue(), Some("视频分片返回 HTTP 502。"));
    for (path, message) in [
        ("fake", "播放清单返回 Fake-IP，当前线路无法安全连接。"),
        ("failure", "播放清单连接失败。"),
    ] {
        let relay = open_with(&format!("https://entry.example/{path}"), true, true, source)?;
        let rejected = player.get(&relay.url).send().await?;
        assert_eq!(rejected.status(), StatusCode::BAD_GATEWAY);
        assert_eq!(relay.probe_issue(), Some(message));
    }
    Ok(())
}

#[tokio::test]
async fn progressive_range_and_head_check_the_upstream_bounds() -> Result<()> {
    async fn progressive(url: Url, method: Method, range: Option<String>) -> Result<Incoming> {
        let expected = range.as_deref();
        assert!(matches!(
            expected,
            Some("bytes=3-9" | "bytes=-7" | "bytes=13-19")
        ));
        let total = if expected == Some("bytes=-7") {
            "bytes 13-19/20"
        } else {
            "bytes 3-9/20"
        };
        Ok(reqwest::Response::from(
            http::Response::builder()
                .url(url)
                .status(StatusCode::PARTIAL_CONTENT)
                .header(header::CONTENT_TYPE, "video/mp4")
                .header(header::CONTENT_LENGTH, "7")
                .header(header::CONTENT_RANGE, total)
                .body(if method == Method::HEAD {
                    ""
                } else {
                    "payload"
                })
                .unwrap(),
        )
        .into())
    }
    let player = Client::builder().no_proxy().build()?;
    let relay = open_with("https://entry.example/film.mp4", false, false, progressive)?;
    let data = player
        .get(&relay.url)
        .header(header::RANGE, "bytes=3-9")
        .send()
        .await?;
    assert_eq!(data.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(data.headers()[header::CONTENT_RANGE], "bytes 3-9/20");
    assert_eq!(data.bytes().await?, "payload");
    let head = player
        .head(&relay.url)
        .header(header::RANGE, "bytes=-7")
        .send()
        .await?;
    assert_eq!(head.status(), StatusCode::PARTIAL_CONTENT);
    assert_eq!(head.headers()[header::CONTENT_RANGE], "bytes 13-19/20");
    assert!(head.bytes().await?.is_empty());
    let wrong_bounds = player
        .get(&relay.url)
        .header(header::RANGE, "bytes=13-19")
        .send()
        .await?;
    assert_eq!(wrong_bounds.status(), StatusCode::BAD_GATEWAY);
    let multi = player
        .get(&relay.url)
        .header(header::RANGE, "bytes=0-1,2-3")
        .send()
        .await?;
    assert_eq!(multi.status(), StatusCode::RANGE_NOT_SATISFIABLE);
    Ok(())
}

#[tokio::test]
async fn drop_stops_the_listener_and_an_inflight_request() -> Result<()> {
    static STARTED: Notify = Notify::const_new();
    static CANCELLED: Notify = Notify::const_new();

    async fn waiting(_: Url, _: Method, _: Option<String>) -> Result<Incoming> {
        struct SignalDrop;
        impl Drop for SignalDrop {
            fn drop(&mut self) {
                CANCELLED.notify_one();
            }
        }
        let _signal = SignalDrop;
        STARTED.notify_one();
        std::future::pending().await
    }

    let relay = open_with("https://entry.example/film.mp4", false, false, waiting)?;
    let url = Url::parse(&relay.url)?;
    let address: SocketAddr = url.authority().parse()?;
    let mut socket = TcpStream::connect(address).await?;
    socket
        .write_all(format!("GET {} HTTP/1.1\r\nHost: {address}\r\n\r\n", url.path()).as_bytes())
        .await?;
    tokio::time::timeout(Duration::from_secs(2), STARTED.notified())
        .await
        .context("upstream request did not start")?;
    drop(relay);
    tokio::time::timeout(Duration::from_secs(2), CANCELLED.notified())
        .await
        .context("upstream request did not cancel")?;
    let mut remaining = Vec::new();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), socket.read_to_end(&mut remaining)).await??,
        0
    );
    // Windows can take just over two seconds to report a refused loopback connection.
    tokio::time::timeout(Duration::from_secs(4), async {
        while TcpStream::connect(address).await.is_ok() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .context("listener stayed reachable after stop")?;
    Ok(())
}

#[tokio::test]
async fn network_change_retires_connections_used_by_the_mobile_client() -> Result<()> {
    let _network = NETWORK_TEST.lock().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let address = listener.local_addr()?;
    let server = tokio::spawn(async move {
        while let Ok((socket, peer)) = listener.accept().await {
            tokio::spawn(async move {
                let (mut read, mut write) = socket.into_split();
                let name = peer.port().to_string();
                let answer = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{name}",
                    name.len()
                );
                while relay::request(&mut read, address).await.is_ok() {
                    if write.write_all(answer.as_bytes()).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    let read_socket = |host: &'static str| async move {
        let client = tracker_clients()?.pinned(host, vec![address])?;
        Ok::<_, anyhow::Error>(client.get(format!("http://{address}/")).send().await?.text().await?)
    };
    let media = media_origin()?;
    assert!(std::sync::Arc::ptr_eq(&media, &media_origin()?));
    let first = read_socket("first.test").await?;
    let second = read_socket("second.test").await?;
    assert_ne!(first, second);
    assert_eq!(read_socket("first.test").await?, first);
    assert_eq!(read_socket("second.test").await?, second);
    network_changed();
    assert_ne!(read_socket("first.test").await?, first);
    assert_ne!(read_socket("second.test").await?, second);
    assert!(!std::sync::Arc::ptr_eq(&media, &media_origin()?));
    network_changed();
    server.abort();
    Ok(())
}

#[tokio::test]
async fn tracker_rejects_nonconfigured_endpoints_before_fetching() {
    for address in [
        "http://127.0.0.1/announce?info_hash=%00",
        "https://tracker.nekomi.cn:444/announce?info_hash=%00",
        "https://tracker.nekomi.cn/account?info_hash=%00",
        "https://tracker.nekomi.cn/announce?info_hash=%00#fragment",
    ] {
        for prefer_system_proxy in [false, true] {
            assert_eq!(
                tracker_announce(address, prefer_system_proxy).await.unwrap_err().to_string(),
                "BT tracker 地址无效。"
            );
        }
    }
}

#[test]
fn platform_proxy_accepts_only_clean_origins_and_explicit_choices() {
    for origin in ["http://fixture.example", "https://fixture.example", "https://8.8.8.8"] {
        assert!(checked_origin(origin).is_ok());
    }
    for rejected in [
        "https://fixture.example/path", "https://fixture.example?query", "https://fixture.example#frag",
        "https://u@fixture.example", "https://127.0.0.1", "https://10.1.0.1", "https://[::1]",
        "https://198.18.1.1", "https://fixture.local", "https://fixture.example:8080", "file:///path",
    ] {
        assert!(checked_origin(rejected).is_err());
    }
    assert!(checked_proxy("DIRECT").unwrap().is_none());
    assert_eq!(
        checked_proxy("http://[0:0:0:0:0:0:0:1]:8080").unwrap(),
        checked_proxy("http://[::1]:8080").unwrap()
    );
    for proxy in ["http://127.0.0.1:8080", "http://[::1]:8080", "http://proxy.example:8888"] {
        assert!(checked_proxy(proxy).unwrap().is_some());
    }
    for rejected in [
        "", "DIRECT; PROXY localhost:8080", "http://u@127.0.0.1:8080", "http://127.0.0.1:8080/path",
        "http://127.0.0.1:8080?query", "http://127.0.0.1:0", "http://127.0.0.1:65536",
        "http://127.0.0.1", "socks5://127.0.0.1:8080", "http://a..example:8080",
    ] {
        assert!(checked_proxy(rejected).is_err());
    }
}

#[tokio::test]
async fn relay_modes_are_validated_before_binding_and_do_not_fetch_on_open() {
    let url = "https://fixture.example/video";
    for mode in ["system", "auto", "direct"] {
        let relay = open_with_mode(url, false, false, mode).unwrap();
        assert!(relay.url.starts_with("http://127.0.0.1:"));
    }
    for mode in ["", "DIRECT", "proxy", "http://127.0.0.1"] {
        assert!(open_with_mode(url, true, false, mode).is_err());
    }
    assert!(open_with_mode("https://[::1]/test", false, false, "direct").is_err());
}
