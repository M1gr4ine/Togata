#![cfg(feature = "fixture")]

use std::collections::HashMap;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Value, json};
use url::Url;

const BINARY: &str = env!("CARGO_BIN_EXE_togata-stream");

struct TestRun {
    directory: PathBuf,
    root: PathBuf,
}

impl TestRun {
    fn new() -> Self {
        let workspace = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(1)
            .unwrap();
        let root = workspace.join("_work/win3/stream");
        fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let directory = root.join(format!("test-{}-{nonce}", std::process::id()));
        fs::create_dir(&directory).unwrap();
        Self { directory, root }
    }

    fn fixtures(&self) {
        let workspace = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(1)
            .unwrap();
        let cached = workspace.join(".tools/engine/ffmpeg/ffmpeg.exe");
        let ffmpeg = std::env::var_os("TOGATA_TEST_FFMPEG")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                if cached.exists() {
                    cached
                } else {
                    PathBuf::from("ffmpeg.exe")
                }
            });
        let ff = |options: &[&str]| {
            let output = Command::new(&ffmpeg)
                .args(["-nostdin", "-hide_banner", "-loglevel", "error", "-y"])
                .current_dir(&self.directory)
                .args(options)
                .output()
                .expect("FFmpeg needs lavfi, libx264, libx265 and libvpx-vp9");
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
        };
        ff(&[
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=854x478:rate=24",
            "-an",
            "-t",
            "8",
            "-g",
            "24",
            "-threads",
            "2",
            "-preset",
            "ultrafast",
            "-c:v",
            "libx264",
            "-movflags",
            "+faststart",
            "base.mp4",
        ]);
        ff(&[
            "-i",
            "base.mp4",
            "-c",
            "copy",
            "-an",
            "-f",
            "hls",
            "-hls_time",
            "2",
            "-hls_playlist_type",
            "vod",
            "-hls_segment_filename",
            "%d.ts",
            "small.m3u8",
        ]);
        ff(&[
            "-stream_loop",
            "7",
            "-i",
            "base.mp4",
            "-c",
            "copy",
            "-an",
            "-movflags",
            "+faststart",
            "range.mp4",
        ]);
        fs::create_dir(self.directory.join("public")).unwrap();
        ff(&["-i", "base.mp4", "-c", "copy", "-an", "public/tail.mp4"]);
        fs::copy(
            self.directory.join("range.mp4"),
            self.directory.join("handoff.mp4"),
        )
        .unwrap();
        fs::write(
            self.directory.join("public/not-video.mp4"),
            vec![b'X'; 600_000],
        )
        .unwrap();
        ff(&[
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=640x360:rate=12",
            "-an",
            "-t",
            "3",
            "-c:v",
            "libvpx-vp9",
            "-deadline",
            "realtime",
            "-threads",
            "2",
            "small.webm",
        ]);
        ff(&[
            "-f",
            "lavfi",
            "-i",
            "testsrc2=size=3840x1608:rate=8",
            "-an",
            "-t",
            "1",
            "-g",
            "8",
            "-threads",
            "2",
            "-preset",
            "ultrafast",
            "-c:v",
            "libx265",
            "-x265-params",
            "log-level=error:pools=2:frame-threads=2",
            "-f",
            "mpegts",
            "wide.ts",
        ]);
        self.write(
            "wide.m3u8",
            "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nwide.ts\n#EXT-X-ENDLIST\n",
        );
        self.write("master.m3u8", "#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"中文,简体\",LANGUAGE=\"zh-Hans\",DEFAULT=YES,URI=\"track.vtt\"\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"私网\",URI=\"https://127.0.0.1/hidden.vtt\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720,SUBTITLES=\"subs\"\nsmall.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=12000000,RESOLUTION=3840x1608\nwide.m3u8\n");
        self.write("track.vtt", "WEBVTT\n\n00:00:00.000 --> 00:00:02.000 align:start\n<c.big>中文安全字幕</c> &lt;b&gt;test&lt;/b&gt; &hellip; &eacute;\n");
        let playlist = |link| {
            format!("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n{link}\n#EXT-X-ENDLIST\n")
        };
        self.write("split.m3u8", &playlist("0.ts?split=245760"));
        self.write("changed.m3u8", &playlist("0.ts?split=245760&change=1"));
        self.write("private.m3u8", &playlist("https://10.0.0.1/t.ts"));
        self.write(
            "protected.m3u8",
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nhttps://denied.example/main.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=854x478\nsmall.m3u8\n",
        );
        self.write(
            "encrypted.m3u8",
            &playlist("#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n0.ts"),
        );
        let mut jump = String::from("#EXTM3U\n#EXT-X-TARGETDURATION:2\n");
        for segment in 0..28 {
            jump.push_str("#EXTINF:2,\n");
            jump.push_str(match segment {
                19 => "19.ts\n",
                22 => "22.ts\n",
                _ => "0.ts\n",
            });
        }
        jump.push_str("#EXT-X-ENDLIST\n");
        self.write("jump.m3u8", &jump);
        fs::write(self.directory.join("19.ts"), [0; 188 * 5]).unwrap();
        fs::copy(self.directory.join("0.ts"), self.directory.join("22.ts")).unwrap();
    }

    fn write(&self, file: &str, text: &str) {
        fs::write(self.directory.join(file), text).unwrap();
    }
}

impl Drop for TestRun {
    fn drop(&mut self) {
        if let Ok(resolved) = self.directory.canonicalize()
            && resolved.parent() == Some(self.root.as_path())
        {
            fs::remove_dir_all(resolved)
                .expect("release all fixture file handles before removing samples");
        }
    }
}

struct Worker {
    process: Child,
    stdin: Option<ChildStdin>,
    output: Receiver<Value>,
    buffered: HashMap<i64, Value>,
    trace_lines: Receiver<Value>,
    trace: Vec<Value>,
    events: Vec<Value>,
    id: i64,
}

impl Worker {
    fn new(path: &Path) -> Self {
        let mut process = Command::new(BINARY)
            .args([
                "--fixture",
                path.to_str().unwrap(),
                "--fixture-delay-ms",
                "200",
                "--fixture-stall-old",
                "--fixture-trace",
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = process.stdin.take();
        let stderr = process.stderr.take().unwrap();
        let stdout = process.stdout.take().unwrap();
        let (send, output) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else {
                    break;
                };
                let value =
                    serde_json::from_str(&line).expect("stdout contains JSON response lines only");
                if send.send(value).is_err() {
                    break;
                }
            }
        });
        let (traces, trace_lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                let value = serde_json::from_str(&line).expect("fixture stderr trace is JSON");
                if traces.send(value).is_err() {
                    break;
                }
            }
        });
        Self {
            process,
            stdin,
            output,
            buffered: HashMap::new(),
            trace_lines,
            trace: Vec::new(),
            events: Vec::new(),
            id: 0,
        }
    }

    fn await_trace(&mut self, name: &str, phase: &str, offset: usize) {
        let until = Instant::now() + Duration::from_secs(3);
        while !self.trace.iter().any(|entry| {
            entry["name"] == name && entry["phase"] == phase && entry["target"] == offset
        }) {
            self.trace.push(
                self.trace_lines
                    .recv_timeout(until.saturating_duration_since(Instant::now()))
                    .expect("missing upstream trace"),
            );
        }
    }

    fn send(&mut self, mut value: Value) -> i64 {
        self.id += 1;
        value["id"] = json!(self.id);
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{value}").unwrap();
        stdin.flush().unwrap();
        self.id
    }

    fn media(&mut self, op: &str, filename: &str, kind: &str, target: u32) -> i64 {
        self.send(json!({"op": op, "url": format!("https://fixture.example/{filename}"), "kind": kind, "target": target, "mode": "system"}))
    }

    fn read(&mut self) {
        let message = self
            .output
            .recv_timeout(Duration::from_secs(25))
            .expect("worker wrote response");
        if let Some(id) = message["id"].as_i64() {
            self.buffered.insert(id, message);
        } else {
            self.events.push(message);
        }
    }

    fn response(&mut self, id: i64) -> Value {
        loop {
            if let Some(value) = self.buffered.remove(&id) {
                return value;
            }
            self.read();
        }
    }

    fn ok(&mut self, id: i64) -> Value {
        let value = self.response(id);
        assert!(value["error"].is_null(), "{value}");
        value["result"].clone()
    }

    fn stop(&mut self) {
        self.stdin.take();
        let begin = Instant::now();
        loop {
            if let Some(status) = self.process.try_wait().unwrap() {
                assert!(status.success(), "{status}");
                return;
            }
            assert!(
                begin.elapsed() < Duration::from_secs(5),
                "EOF did not release the media process"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        if self.process.try_wait().ok().flatten().is_none() {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }
}

fn connect(url: &Url, method: &str, range: Option<&str>, host: Option<&str>) -> TcpStream {
    let address = url.socket_addrs(|| None).unwrap()[0];
    let mut stream = TcpStream::connect_timeout(&address, Duration::from_secs(2)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(25)))
        .unwrap();
    let default_host = address.to_string();
    let host = host.unwrap_or(&default_host);
    let range = range.map_or_else(String::new, |range| format!("Range: {range}\r\n"));
    write!(
        stream,
        "{method} {} HTTP/1.1\r\nHost: {host}\r\n{range}Connection: close\r\n\r\n",
        url.path()
    )
    .unwrap();
    stream
}

fn request(url: &Url, method: &str, range: Option<&str>, host: Option<&str>) -> (String, Vec<u8>) {
    let mut stream = connect(url, method, range, host);
    let mut response = Vec::new();
    stream.read_to_end(&mut response).unwrap();
    let at = response
        .windows(4)
        .position(|bytes| bytes == b"\r\n\r\n")
        .unwrap()
        + 4;
    let body = response.split_off(at);
    (String::from_utf8(response).unwrap(), body)
}

#[test]
fn stdio_and_real_loopback_cover_quality_subtitles_ranges_and_cleanup() {
    let run = TestRun::new();
    run.fixtures();
    let mut worker = Worker::new(&run.directory);
    let top = worker.media("check", "master.m3u8", "hls", 2160);
    let low = worker.media("check", "master.m3u8", "hls", 720);
    let top = worker.ok(top);
    assert_eq!(
        (top["width"].as_u64(), top["height"].as_u64()),
        (Some(3840), Some(1608))
    );
    assert_eq!(top["codec"], "H.265");
    assert_eq!(top["measured"], true);
    let low = worker.ok(low);
    // A cached probe of the identical media URL cannot bypass a newly saved block.
    let mut rules = json!({"fixture.example": "block"});
    let label = "a".repeat(63);
    for i in 0..127 {
        let pattern = format!("*.{i:03}.{}.{label}.{label}.{label}", "x".repeat(57));
        rules[pattern] = json!("system");
    }
    let blocked: Vec<_> = (0..128)
        .map(|i| format!("*.{i:03}.{label}.{}.example", "x".repeat(18)))
        .collect();
    assert_eq!(blocked.iter().map(String::len).sum::<usize>(), 12 * 1024);
    for op in ["check", "warm", "open"] {
        let blocked = worker.send(json!({
            "op": op,
            "url": "https://fixture.example/master.m3u8",
            "kind": "hls",
            "target": 720,
            "mode": "system",
            "protection": {
                "strict": false, "rules": rules, "blocked": blocked, "proxy": "127.0.0.1:7890"
            }
        }));
        let reply = worker.response(blocked);
        assert_eq!(reply["code"], "policy-blocked");
        assert!(reply.get("result").is_none());
    }
    assert_eq!(
        (low["width"].as_u64(), low["height"].as_u64()),
        (Some(854), Some(478))
    );
    assert_eq!(low["codec"], "H.264");
    assert_eq!(low["subtitles"][0]["url"], "");
    assert_eq!(low["subtitles"].as_array().unwrap().len(), 1);
    assert_eq!(low["subtitles"][0]["label"], "中文,简体");

    // A cached master from another policy must not suppress the new block event.
    for protection in [
        json!({"strict": false, "rules": {"denied.example": "block"}}),
        json!({
            "strict": false, "rules": {"denied.example": "system"},
            "blocked": ["denied.example"], "proxy": "127.0.0.1:7890"
        }),
    ] {
        let fallback = worker.send(json!({
            "op": "check", "url": "https://fixture.example/protected.m3u8",
            "kind": "hls", "target": 1080, "mode": "system", "protection": protection
        }));
        assert_eq!(worker.ok(fallback)["width"], 854);
        assert_eq!(
            worker.events.pop(),
            Some(json!({"event":"protection", "code":"policy-blocked"}))
        );
    }

    let warm = worker.media("warm", "master.m3u8", "hls", 720);
    let open = worker.media("open", "master.m3u8", "hls", 720);
    let opened = worker.ok(open);
    let cancel = worker.send(json!({"op":"cancel", "request":warm}));
    worker.ok(cancel);
    assert_eq!(worker.response(warm)["code"], "cancelled");
    let url = Url::parse(opened["url"].as_str().unwrap()).unwrap();
    let report =
        worker.send(json!({"op":"buffer", "stream":opened["stream"], "seconds":16, "speed":1}));
    assert_eq!(worker.ok(report), json!({}));
    let invalid =
        worker.send(json!({"op":"buffer", "stream":opened["stream"], "seconds":-1, "speed":1}));
    assert!(worker.response(invalid)["error"].is_string());
    // A network refresh replies to its own id and leaves an outstanding
    // segment request and the existing relay alive.
    let mut in_flight = connect(&url.join("3.ts").unwrap(), "GET", None, None);
    let change = worker.send(json!({"op":"networkChanged"}));
    assert_eq!(worker.ok(change), json!({}));
    let mut response = Vec::new();
    in_flight.read_to_end(&mut response).unwrap();
    assert!(response.starts_with(b"HTTP/1.1 200"));
    let invalid = worker.send(json!({"op":"networkChanged", "url":"https://fixture.example/"}));
    assert_eq!(worker.response(invalid)["code"], "bad-request");
    let repeated = worker.send(json!({"op":"networkChanged"}));
    assert_eq!(worker.ok(repeated), json!({}));
    let (head, manifest) = request(&url, "GET", None, None);
    assert!(head.starts_with("HTTP/1.1 200"));
    let manifest = String::from_utf8(manifest).unwrap();
    assert!(manifest.contains("0.ts\n"));
    assert!(!manifest.contains("fixture.example"));
    let (head, part) = request(
        &url.join("0.ts").unwrap(),
        "GET",
        Some("bytes=100-299"),
        None,
    );
    assert!(head.starts_with("HTTP/1.1 206"));
    assert_eq!(
        part,
        fs::read(run.directory.join("0.ts")).unwrap()[100..300]
    );
    let seek = worker.send(json!({"op":"seek", "stream":opened["stream"], "seconds":6.2}));
    worker.ok(seek);
    let (head, part) = request(&url.join("3.ts").unwrap(), "GET", None, None);
    assert!(head.starts_with("HTTP/1.1 200"));
    assert_eq!(part, fs::read(run.directory.join("3.ts")).unwrap());
    let (head, _) = request(&url, "GET", None, Some("localhost:1"));
    assert!(head.starts_with("HTTP/1.1 404"));
    let (head, _) = request(&url, "POST", None, None);
    assert!(head.starts_with("HTTP/1.1 405"));
    let (head, _) = request(&url.join("99.ts").unwrap(), "GET", None, None);
    assert!(head.starts_with("HTTP/1.1 404"));
    let subtitle = Url::parse(opened["subtitles"][0]["url"].as_str().unwrap()).unwrap();
    let (head, subtitle) = request(&subtitle, "GET", None, None);
    assert!(head.contains("text/vtt"));
    let text = String::from_utf8(subtitle).unwrap();
    assert!(text.contains("中文安全字幕 test … é"));
    assert!(!text.contains("align:") && !text.contains("<c."));
    let close = worker.send(json!({"op":"close", "stream":opened["stream"]}));
    worker.ok(close);
    let stale =
        worker.send(json!({"op":"buffer", "stream":opened["stream"], "seconds":1, "speed":2}));
    assert!(worker.response(stale)["error"].is_string());

    let jumping = worker.media("open", "jump.m3u8", "hls", 0);
    let jumping = worker.ok(jumping);
    let jump_url = Url::parse(jumping["url"].as_str().unwrap()).unwrap();
    let mut old_socket = connect(&jump_url.join("19.ts").unwrap(), "GET", None, None);
    std::thread::sleep(Duration::from_millis(40));
    let target = worker.send(json!({"op":"seek", "stream":jumping["stream"], "seconds":14.25}));
    worker.ok(target);
    let jump = Instant::now();
    let (head, shifted) = request(&jump_url.join("7.ts").unwrap(), "GET", None, None);
    assert!(head.starts_with("HTTP/1.1 200"));
    // This playlist reuses the opening TS file at 14 s. The relay must
    // realign its clock even on a cold jump with no previous segment.
    let first = fs::read(run.directory.join("0.ts")).unwrap();
    assert_eq!(shifted.len(), first.len());
    assert_ne!(shifted.as_slice(), first.as_slice(), "TS timestamps still start at zero");
    old_socket
        .set_read_timeout(Some(Duration::from_secs(1)))
        .unwrap();
    let mut abandoned = Vec::new();
    old_socket.read_to_end(&mut abandoned).unwrap();
    assert!(abandoned.is_empty() && jump.elapsed() < Duration::from_secs(1));
    let speculation =
        worker.send(json!({"op":"seek", "stream":jumping["stream"], "seconds":44.625}));
    worker.ok(speculation);
    worker.await_trace("22", "start", 22);
    let known = worker
        .send(json!({"op":"seek", "stream":jumping["stream"], "seconds":14.25, "cached":true}));
    worker.ok(known);
    worker.await_trace("22", "abort", 22);
    assert!(
        request(&jump_url.join("7.ts").unwrap(), "GET", None, None)
            .0
            .starts_with("HTTP/1.1 200")
    );
    let close = worker.send(json!({"op":"close", "stream":jumping["stream"]}));
    worker.ok(close);
    assert!(
        worker.events.is_empty(),
        "superseded segment produced an active fault"
    );

    let split = worker.media("open", "split.m3u8", "hls", 0);
    let split = worker.ok(split);
    let split_url = Url::parse(split["url"].as_str().unwrap())
        .unwrap()
        .join("0.ts")
        .unwrap();
    let (head, segment) = request(&split_url, "GET", None, None);
    assert!(head.starts_with("HTTP/1.1 200"));
    assert_eq!(segment, fs::read(run.directory.join("0.ts")).unwrap());
    let changed = worker.media("open", "changed.m3u8", "hls", 0);
    let changed = worker.ok(changed);
    let changed_url = Url::parse(changed["url"].as_str().unwrap())
        .unwrap()
        .join("0.ts")
        .unwrap();
    assert!(
        request(&changed_url, "GET", None, None)
            .0
            .starts_with("HTTP/1.1 502")
    );
    while worker.events.is_empty() {
        worker.read();
    }
    assert_eq!(worker.events[0]["event"], "fault");
    assert_eq!(worker.events[0]["stream"], changed["stream"]);
    for (forbidden, code) in [
        ("private.m3u8", "policy-blocked"),
        ("encrypted.m3u8", "failed"),
    ] {
        let rejected = worker.media("check", forbidden, "hls", 0);
        assert_eq!(worker.response(rejected)["code"], code);
    }

    let plain = worker.media("check", "public/tail.mp4", "file", 0);
    let plain = worker.ok(plain);
    assert_eq!(
        (plain["width"].as_u64(), plain["height"].as_u64()),
        (Some(854), Some(478))
    );
    assert_eq!(plain["measured"], true);
    let denied = worker.media("check", "public/not-video.mp4", "file", 0);
    assert_eq!(worker.response(denied)["code"], "failed");
    for op in ["warm", "open"] {
        let unsupported = worker.media(op, "public/tail.mp4", "file", 0);
        assert_eq!(worker.response(unsupported)["code"], "not-applicable");
    }

    let warm = worker.media("warm", "handoff.mp4", "file", 0);
    worker.await_trace("handoff", "block", 0);
    let open = worker.media("open", "handoff.mp4", "file", 0);
    let handed = worker.ok(open);
    assert!(
        !worker
            .trace
            .iter()
            .any(|trace| trace["name"] == "handoff" && trace["phase"] == "done")
    );
    let unrelated = worker.media("warm", "range.mp4?other=1", "file", 0);
    let cancel = worker.send(json!({"op":"cancel", "request":unrelated}));
    worker.ok(cancel);
    assert_eq!(worker.response(unrelated)["code"], "cancelled");
    let cancel = worker.send(json!({"op":"cancel", "request":warm}));
    worker.ok(cancel);
    assert_eq!(worker.response(warm)["code"], "cancelled");
    let handed_url = Url::parse(handed["url"].as_str().unwrap()).unwrap();
    assert_eq!(
        request(&handed_url, "GET", Some("bytes=0-4194303"), None).1,
        fs::read(run.directory.join("handoff.mp4")).unwrap()[..4 * 1024 * 1024]
    );
    worker.await_trace("handoff", "done", 0);

    let warm = worker.media("warm", "range.mp4", "file", 0);
    let info = worker.ok(warm);
    assert_eq!(
        (info["width"].as_u64(), info["height"].as_u64()),
        (Some(854), Some(478))
    );
    let file = worker.media("open", "range.mp4", "file", 0);
    let file = worker.ok(file);
    let file_url = Url::parse(file["url"].as_str().unwrap()).unwrap();
    let contents = fs::read(run.directory.join("range.mp4")).unwrap();
    let crossing = (4 * 1024 * 1024 - 123)..(4 * 1024 * 1024 + 456);
    let range = format!("bytes={}-{}", crossing.start, crossing.end - 1);
    let (head, returned) = request(&file_url, "GET", Some(&range), None);
    assert!(head.starts_with("HTTP/1.1 206"));
    assert_eq!(returned, contents[crossing]);
    assert_eq!(
        request(&file_url, "GET", Some("bytes=-1234"), None).1,
        contents[contents.len() - 1234..]
    );
    let (head, body) = request(&file_url, "HEAD", None, None);
    assert!(head.contains(&format!("Content-Length: {}\r\n", contents.len())) && body.is_empty());
    let (head, _) = request(&file_url, "GET", Some("bytes=0-1,7-9"), None);
    assert!(head.starts_with("HTTP/1.1 416"));
    let start = 4 * 1024 * 1024 + 256 * 1024;
    let end = start + 512 * 1024;
    let requested = format!("bytes={}-{}", start, end - 1);
    for _ in 0..2 {
        assert_eq!(
            request(&file_url, "GET", Some(&requested), None).1,
            contents[start..end]
        );
    }
    worker.await_trace("range", "start", start);
    let far = 5 * 1024 * 1024;
    let continuation = far + 4 * 1024 * 1024;
    let end = continuation + 128 * 1024;
    let requested = format!("bytes={far}-{}", end - 1);
    assert_eq!(
        request(&file_url, "GET", Some(&requested), None).1,
        contents[far..end]
    );
    worker.await_trace("range", "start", continuation);
    worker.await_trace("range", "done", far);
    let timestamp = |phase, offset| {
        worker
            .trace
            .iter()
            .find(|entry| {
                entry["name"] == "range" && entry["phase"] == phase && entry["target"] == offset
            })
            .unwrap()["ms"]
            .as_f64()
            .unwrap()
    };
    assert!(
        timestamp("start", continuation) < timestamp("done", far),
        "next window should start before the current window finishes"
    );
    let webm = worker.media("warm", "small.webm", "file", 0);
    let webm = worker.ok(webm);
    assert_eq!(
        (webm["width"].as_u64(), webm["height"].as_u64()),
        (Some(640), Some(360))
    );
    assert_eq!(webm["codec"], "VP9");
    worker.stop();
    while let Ok(traced) = worker.trace_lines.recv_timeout(Duration::from_secs(1)) {
        worker.trace.push(traced);
    }
    for (name, offset) in [("handoff", 0), ("range", start)] {
        let fetched = worker
            .trace
            .iter()
            .filter(|entry| {
                entry["name"] == name && entry["phase"] == "start" && entry["target"] == offset
            })
            .count();
        assert_eq!(
            fetched, 1,
            "reused bytes must not start a duplicate upstream range"
        );
    }
}
