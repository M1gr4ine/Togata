use super::*;
use crate::manifest;
use std::net::SocketAddr;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};

fn string(s: &str) -> String {
    format!("{}:{s}", s.len())
}

fn torrent(url_list: &str, multi: bool) -> Vec<u8> {
    let info = if multi {
        concat!(
            "5:filesl",
            "d6:lengthi3e4:pathl5:a.srtee",
            "d4:attr1:p6:lengthi1e4:pathl4:.pad1:1ee",
            "d6:lengthi12e4:pathl1:d11:film #1.mp4ee",
            "d6:lengthi4e4:pathl5:z.jpgee",
            "e4:name7:Box Set12:piece lengthi10e",
        )
    } else {
        "6:lengthi12e4:name9:movie.mp412:piece lengthi8e"
    };
    format!(
        "d4:infod{info}6:pieces40:{}e8:url-list{url_list}e",
        "x".repeat(40)
    )
    .into_bytes()
}

fn video(raw: &[u8]) -> manifest::Video {
    manifest::validate(raw, None, vec![]).unwrap()
}

fn build(raw: &[u8], extra: &[String]) -> Arc<WebSeeds> {
    from_sources(
        raw,
        "local.torrent",
        &video(raw),
        extra,
        CancellationToken::new(),
    )
    .unwrap()
}

#[test]
fn public_url_and_dns_guards() {
    for url in [
        "http://127.1/a",
        "http://2130706433/a",
        "https://[::1]/a",
        "https://8.8.8.8/a",
        "http://a.local/a",
        "http://home.arpa/a",
        "http://a.internal/a",
        "http://a..com/a",
        "http://a.invalid/a",
        "https://user:pass@cdn.example.com/a",
        "https://@cdn.example.com/a",
        "https://cdn.example.com:80/a",
        "http://cdn.example.com:443/a",
        "https://cdn.example.com/a#x",
        "http://cdn.example.com/%0A",
        "https://cdn.example.com/%",
        "http://cdn.example.com/a%5cb",
        "https://cdn.example.com/%xx",
        "http://cdn.9test/a",
        "http://cdn.example.com/\\a",
        "ftp://cdn.example.com/a",
        "https:///cdn.example.com/a",
        "https://cdn.example.com/a b",
    ] {
        assert!(http::checked(url).is_none());
    }
    assert!(http::checked("https://cdn.example.com:443/a").is_some());
    assert!(http::checked("http://cdn.example.com:80/a").is_some());
    let good: SocketAddr = "8.8.8.8:0".parse().unwrap();
    assert!(http::public_answers(&[good]));
    assert!(!http::public_answers(&[]));
    for addr in [
        "127.0.0.1:0",
        "192.168.1.1:0",
        "10.0.0.1:0",
        "169.254.169.254:0",
        "198.18.2.3:0",
        "198.19.255.255:0",
        "[::ffff:127.0.0.1]:0",
        "[::1]:0",
        "[fc00::1]:0",
        "[2001:2::1]:0",
        "[fe80::1]:0",
    ] {
        assert!(!http::public_answers(&[good, addr.parse().unwrap()]));
    }
}

#[test]
fn source_order_paths_and_privacy() {
    let raw = torrent(
        &format!(
            "l{}{}e",
            string("https://a.example.com/dir/"),
            string("https://b.example.com/clip")
        ),
        false,
    );
    let input = "magnet:?ws=https%3A%2F%2Fa.example.com%2Fdir%2F&AS=https%3A%2F%2Fc.example.com%2Fd%3Fx%3D1";
    let seeds = from_sources(
        &raw,
        input,
        &video(&raw),
        &[
            "https://mirror.example.com/file".into(),
            "https://ignored.example.com/".into(),
        ],
        CancellationToken::new(),
    )
    .unwrap();
    assert_eq!(seeds.sources.len(), 4);
    assert_eq!(seeds.sources[0].url.path(), "/file");
    assert_eq!(seeds.sources[1].url.path(), "/dir/movie.mp4");
    assert_eq!(seeds.sources[2].url.query(), Some("x=1"));
    assert_eq!(seeds.sources[3].url.path(), "/clip");
    assert_eq!(
        seeds.stats(),
        json!({
            "webSeedBytes":0,"webSeedCount":4,"webSeedRate":0,
            "webSeedVerifiedBytes":0,"webSeedRoute":null,
            "webSeedAttempts":0,"webSeedLastError":null,
        })
    );
    let raw = torrent("le", false);
    assert!(
        from_sources(
            &raw,
            "local.torrent?ws=https://a.example.com/",
            &video(&raw),
            &[],
            CancellationToken::new()
        )
        .is_none()
    );
}

#[test]
fn v2_uses_selected_tree_leaf_instead_of_index_zero() {
    let raw = format!(
        "d4:infod9:file treed5:a.txtd0:d6:lengthi1e11:pieces root32:{}ee8:film.mp4d0:d6:lengthi12e11:pieces root32:{}eee12:meta versioni2e4:name3:box12:piece lengthi16384ee8:url-list{}e",
        "a".repeat(32), "b".repeat(32), string("https://cdn.example.com/pub/"),
    ).into_bytes();
    let seeds = build(&raw, &[]);
    assert_eq!(seeds.sources[0].url.path(), "/pub/box/film.mp4");
}

async fn request(stream: &mut TcpStream) -> (String, String) {
    let mut data = Vec::new();
    while !data.ends_with(b"\r\n\r\n") {
        assert!(data.len() < 16_384);
        data.push(stream.read_u8().await.unwrap());
    }
    let request = String::from_utf8(data).unwrap();
    let lower = request.to_ascii_lowercase();
    assert!(lower.contains("\r\naccept-encoding: identity\r\n"));
    assert!(!lower.contains("referer:") && !lower.contains("cookie:"));
    let path = request.split_whitespace().nth(1).unwrap().to_owned();
    let range = lower
        .lines()
        .find_map(|l| l.strip_prefix("range: bytes="))
        .unwrap()
        .to_owned();
    (path, range)
}

fn partial(range: &str, body: &str) -> String {
    format!(
        "206 Partial Content\r\nContent-Range: bytes {range}\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

async fn serve(
    count: usize,
    reply: impl Fn(&str, &str) -> String + Send + 'static,
) -> (http::TestSource, JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let seed = test_source(listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        for _ in 0..count {
            let (mut socket, _) = listener.accept().await.unwrap();
            let (path, range) = request(&mut socket).await;
            let response = format!("HTTP/1.1 {}", reply(&path, &range));
            let response = response.replacen("\r\n", "\r\nConnection: close\r\n", 1);
            socket.write_all(response.as_bytes()).await.unwrap();
        }
    });
    (seed, task)
}

#[tokio::test]
async fn complete_boundary_pieces_only_from_one_tree() {
    let (tree, task) = serve(4, |path, range| match (path, range) {
        ("/Box%20Set/a.srt", "0-2") => partial("0-2/3", "abc"),
        ("/Box%20Set/d/film%20%231.mp4", "0-5") => partial("0-5/12", "012345"),
        ("/Box%20Set/d/film%20%231.mp4", "6-11") => partial("6-11/12", "6789ab"),
        ("/Box%20Set/z.jpg", "0-3") => partial("0-3/4", "wxyz"),
        _ => panic!("unexpected path or range"),
    })
    .await;
    let raw = torrent(&string(&tree.url()), true);
    let seeds = build(&raw, &[]);
    assert!(seeds.fetch_piece(-3, 10).await.is_err());
    assert!(seeds.fetch_piece(-4, 9).await.is_err());
    assert!(seeds.fetch(6, 10).await.is_err());
    assert_eq!(seeds.fetch_piece(-4, 10).await.unwrap(), b"abc\x00012345");
    assert_eq!(seeds.fetch_piece(6, 10).await.unwrap(), b"6789abwxyz");
    task.await.unwrap();
    assert_eq!(seeds.stats()["webSeedBytes"], 19);
    assert_eq!(seeds.stats()["webSeedAttempts"], 4);
    let mirror = build(&torrent("le", true), &[format!("{}film.mp4", tree.url())]);
    assert!(mirror.fetch_piece(-4, 10).await.is_err());
    assert!(mirror.fetch_piece(6, 10).await.is_err());
    assert_eq!(mirror.state.lock().unwrap().scores[0].failures, 0);
}

#[tokio::test]
async fn exact_range_only_and_no_sensitive_error_messages() {
    let correct = partial("2-4/12", "xyz");
    for response in [
        correct.replace("206 Partial Content", "200 OK"),
        correct.replace("2-4/12", "3-5/12"),
        correct.replace("2-4/12", "2-4/*"),
        correct.replace("2-4/12", "2-4/13"),
        correct.replace("2-4/12", "2-4/12\r\nContent-Range: bytes 2-4/12"),
        correct.replace("xyz", "x"),
        correct.replace("Length: 3", "Length: 4"),
        correct.replace("Length: 3", "Length: 3\r\nContent-Encoding: gzip"),
        "302 Found\r\nLocation: /other\r\nContent-Length: 0\r\n\r\n".to_owned(),
    ] {
        let (seed, task) = serve(1, move |_, _| response.clone()).await;
        let seeds = build(
            &torrent("le", false),
            &[format!("{}clip?test=secret", seed.url())],
        );
        let error = seeds.fetch(2, 3).await.unwrap_err();
        assert!(!format!("{error:?}").contains("secret"));
        assert_eq!(seeds.stats()["webSeedBytes"], 0);
        assert_eq!(seeds.stats()["webSeedAttempts"], 1);
        assert!(matches!(
            seeds.stats()["webSeedLastError"].as_str(),
            Some("http" | "range")
        ));
        assert!(seeds.choose(false, &[]).is_none());
        task.await.unwrap();
    }
}

#[tokio::test]
async fn failover_reject_and_cancellation() {
    let (bad, first) = serve(1, |_, _| partial("0-2/12", "bad")).await;
    let (good, second) = serve(1, |_, _| partial("2-4/12", "xyz")).await;
    let seeds = build(
        &torrent("le", false),
        &[format!("{}a", bad.url()), format!("{}b", good.url())],
    );
    assert!(seeds.fetch(u64::MAX, 2).await.is_err());
    assert!(seeds.fetch(0, 0).await.is_err());
    assert_eq!(seeds.fetch(2, 3).await.unwrap(), b"xyz");
    first.await.unwrap();
    second.await.unwrap();
    assert_eq!(seeds.stats()["webSeedBytes"], 3);
    assert!(seeds.stats()["webSeedRate"].as_u64().unwrap() > 0);
    assert_eq!(seeds.stats()["webSeedLastError"], "range");
    seeds.reject(2);
    assert_eq!(seeds.stats()["webSeedLastError"], "hash");
    assert!(!seeds.sources[0].rejected.is_cancelled());
    assert!(seeds.sources[1].rejected.is_cancelled());

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let guard = test_source(listener.local_addr().unwrap());
    let seeds = build(&torrent("le", false), &[format!("{}wait", guard.url())]);
    let work = seeds.clone();
    let task = tokio::spawn(async move { work.fetch(0, 3).await });
    let (mut socket, _) = timeout(Duration::from_secs(3), listener.accept())
        .await
        .unwrap()
        .unwrap();
    request(&mut socket).await;
    seeds.stop.cancel();
    assert!(
        timeout(Duration::from_secs(1), task)
            .await
            .unwrap()
            .unwrap()
            .is_err()
    );
    assert_eq!(seeds.state.lock().unwrap().scores[0].active, 0);
    assert_eq!(seeds.memory.available_permits(), 64);
    assert_eq!(seeds.requests.available_permits(), 6);
    let url = guard.url();
    drop(guard);
    assert!(http::checked(&url).is_none());
}

#[tokio::test]
async fn one_mirror_retries_a_timeout_without_reusing_partial_bytes() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let guard = test_source(listener.local_addr().unwrap());
    let seeds = build(&torrent("le", false), &[format!("{}video", guard.url())]);
    let server = async {
        let (mut stalled, _) = listener.accept().await.unwrap();
        assert_eq!(request(&mut stalled).await.1, "2-4");
        stalled.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-4/12\r\nContent-Length: 3\r\n\r\nx").await.unwrap();
        let (mut second, _) = listener.accept().await.unwrap();
        assert_eq!(request(&mut second).await.1, "2-4");
        second
            .write_all(format!("HTTP/1.1 {}", partial("2-4/12", "abc")).as_bytes())
            .await
            .unwrap();
    };
    let result = timeout(Duration::from_secs(8), async {
        tokio::join!(seeds.fetch(2, 3), server).0
    })
    .await
    .unwrap()
    .unwrap();
    assert_eq!(result, b"abc");
    assert_eq!(seeds.stats()["webSeedLastError"], "timeout");
    assert_eq!(seeds.stats()["webSeedAttempts"], 2);
    assert_eq!(seeds.stats()["webSeedBytes"], 3);
}

#[tokio::test]
async fn direct_mirror_cannot_reuse_an_idle_socket_on_another_network() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let guard = test_source(listener.local_addr().unwrap());
    let seeds = build(&torrent("le", false), &[format!("{}video", guard.url())]);
    let server = async {
        let (mut first, _) = listener.accept().await.unwrap();
        let response = format!("HTTP/1.1 {}", partial("2-4/12", "abc"));
        for _ in 0..2 {
            assert_eq!(request(&mut first).await.1, "2-4");
            first.write_all(response.as_bytes()).await.unwrap();
        }
        let (mut second, _) = listener.accept().await.unwrap();
        assert_eq!(request(&mut second).await.1, "2-4");
        second.write_all(response.as_bytes()).await.unwrap();
        assert_eq!(first.read(&mut [0]).await.unwrap(), 0);
    };
    let fetch = async {
        for _ in 0..2 {
            assert_eq!(seeds.fetch(2, 3).await.unwrap(), b"abc");
        }
        seeds.direct.lock().unwrap().0 = crate::peer_pool::generation().wrapping_sub(1);
        assert_eq!(seeds.fetch(2, 3).await.unwrap(), b"abc");
    };
    timeout(Duration::from_secs(5), async {
        tokio::join!(server, fetch)
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn blocked_dns_classification_has_no_host_or_query() {
    struct Refuse;
    impl reqwest::dns::Resolve for Refuse {
        fn resolve(&self, _: reqwest::dns::Name) -> reqwest::dns::Resolving {
            Box::pin(async { Err(http::DnsBlocked.into()) })
        }
    }
    let seeds = build(
        &torrent("le", false),
        &["https://cdn.example.com/file?test=secret".into()],
    );
    seeds.direct.lock().unwrap().1 = reqwest::Client::builder()
        .no_proxy()
        .dns_resolver(Arc::new(Refuse))
        .build()
        .unwrap();
    assert!(seeds.fetch(1, 3).await.is_err());
    let stats = seeds.stats();
    assert_eq!(stats["webSeedAttempts"], 1);
    assert_eq!(stats["webSeedLastError"], "dnsBlocked");
    assert!(!stats.to_string().contains("example") && !stats.to_string().contains("secret"));
}

#[tokio::test]
async fn bounded_parallel_requests_share_origin_slots_and_cancel_waiters() {
    let one = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let two = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let a = test_source(one.local_addr().unwrap());
    let b = test_source(two.local_addr().unwrap());
    let seeds = build(
        &torrent("le", false),
        &[
            format!("{}movie", a.url()),
            format!("{}alias", a.url()),
            format!("{}movie", b.url()),
        ],
    );
    assert!(Arc::ptr_eq(
        &seeds.sources[0].slots,
        &seeds.sources[1].slots
    ));
    let mut tasks = Vec::new();
    for offset in 0..12 {
        let work = seeds.clone();
        tasks.push(tokio::spawn(async move { work.fetch(offset, 1).await }));
    }
    let mut sockets = Vec::new();
    let mut count = [0; 2];
    timeout(Duration::from_secs(3), async {
        for _ in 0..6 {
            let (mut socket, index) = tokio::select! {
                result = one.accept() => (result.unwrap().0, 0),
                result = two.accept() => (result.unwrap().0, 1),
            };
            request(&mut socket).await;
            sockets.push(socket);
            count[index] += 1;
        }
    })
    .await
    .unwrap();
    assert!(count.iter().all(|&n| n <= 4));
    assert_eq!(seeds.requests.available_permits(), 0);
    seeds.stop.cancel();
    for task in tasks {
        assert!(task.await.unwrap().is_err());
    }
    assert!(
        seeds
            .sources
            .iter()
            .all(|s| s.slots.available_permits() == 4)
    );
    assert_eq!(seeds.requests.available_permits(), 6);
    assert_eq!(seeds.memory.available_permits(), 64);
}

#[test]
fn speed_load_and_recent_errors_change_priority() {
    let seeds = build(
        &torrent("le", false),
        &[
            "https://a.example.com/file".into(),
            "https://b.example.com/file".into(),
        ],
    );
    let first = seeds.choose(false, &[]).unwrap();
    assert_eq!(first.index, 0);
    assert_eq!(seeds.choose(false, &[]).unwrap().index, 1);
    drop(first);
    {
        let mut state = seeds.state.lock().unwrap();
        state.record(0, 0, 3000, Duration::from_secs(1));
        state.record(1, 1, 4000, Duration::from_secs(1));
    }
    assert_eq!(seeds.choose(false, &[]).unwrap().index, 1);
    seeds.state.lock().unwrap().scores[1].failures = 1;
    assert_eq!(seeds.choose(false, &[]).unwrap().index, 0);
    seeds.reject(0);
    assert_eq!(seeds.choose(false, &[]).unwrap().index, 1);
    let mut state = seeds.state.lock().unwrap();
    state.prune(Instant::now() + Duration::from_secs(4));
    assert!(state.samples.is_empty());
}
