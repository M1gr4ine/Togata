#![cfg(feature = "fixture")]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use url::Url;

fn atom(tag: &[u8; 4], bytes: &[u8]) -> Vec<u8> {
    let mut output = ((bytes.len() + 8) as u32).to_be_bytes().to_vec();
    output.extend_from_slice(tag);
    output.extend_from_slice(bytes);
    output
}

fn media_prefix(length: usize) -> Vec<u8> {
    let mut bytes = atom(b"ftyp", b"isom\0\0\0\0isom");
    let mut dimensions = 0x0280_0000_u32.to_be_bytes().to_vec();
    dimensions.extend_from_slice(&0x0168_0000_u32.to_be_bytes());
    let mut track = atom(b"tkhd", &dimensions);
    track.extend(atom(b"mdia", &atom(b"hdlr", b"\0\0\0\0\0\0\0\0vide")));
    bytes.extend(atom(b"moov", &atom(b"trak", &track)));
    bytes.extend_from_slice(&((length - bytes.len()) as u32).to_be_bytes());
    bytes.extend_from_slice(b"mdat");
    bytes.extend((bytes.len()..length).map(|index| (index % 251) as u8));
    bytes
}

#[test]
fn real_http_fixture_uses_a_single_direct_range_during_warm_handoff() {
    const PREFIX: usize = 4 * 1024 * 1024;
    const BLOCK: usize = 256 * 1024;
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let endpoint = format!("http://{}/range.mp4", listener.local_addr().unwrap());
    let proxy = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
    let proxy_url = format!("http://{}", proxy.local_addr().unwrap());
    let mut process = Command::new(env!("CARGO_BIN_EXE_togata-stream"))
        .args(["--fixture-range", &endpoint])
        .env("HTTP_PROXY", &proxy_url)
        .env("http_proxy", &proxy_url)
        .env("HTTPS_PROXY", &proxy_url)
        .env("https_proxy", &proxy_url)
        .env_remove("NO_PROXY")
        .env_remove("no_proxy")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = process.stdin.take().unwrap();
    let mut output = BufReader::new(process.stdout.take().unwrap()).lines();
    let mut send = |request: Value| {
        writeln!(input, "{request}").unwrap();
        input.flush().unwrap();
    };
    let mut answer = || serde_json::from_str::<Value>(&output.next().unwrap().unwrap()).unwrap();
    let prefix = media_prefix(PREFIX);
    let expected = prefix.clone();
    let (before_head, accepted) = mpsc::channel();
    let (allow_head, head_gate) = mpsc::channel();
    let (allow_body, body_gate) = mpsc::channel();
    let upstream = std::thread::spawn(move || {
        let (mut socket, _) = listener.accept().unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        let mut lines = BufReader::new(&mut socket).lines();
        assert_eq!(lines.next().unwrap().unwrap(), "GET /range.mp4 HTTP/1.1");
        assert!(
            lines
                .map_while(Result::ok)
                .take_while(|line| !line.is_empty())
                .any(|line| line.eq_ignore_ascii_case("Range: bytes=0-4194303"))
        );
        before_head.send(()).unwrap();
        head_gate.recv_timeout(Duration::from_secs(5)).unwrap();
        write!(socket, "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nETag: \"sample\"\r\nContent-Range: bytes 0-4194303/8388608\r\nContent-Length: 4194304\r\nConnection: close\r\n\r\n").unwrap();
        socket.write_all(&prefix[..BLOCK]).unwrap();
        body_gate.recv_timeout(Duration::from_secs(5)).unwrap();
        socket.write_all(&prefix[BLOCK..]).unwrap();
    });

    let request = |id, op, url: &str| json!({"id": id, "op": op, "url": url, "target": 0, "kind": "file", "mode": "system"});
    send(request(1, "warm", &endpoint));
    accepted
        .recv_timeout(Duration::from_secs(5))
        .expect("the HTTP range must bypass the proxy");
    send(request(2, "open", &endpoint));
    assert_eq!(answer()["code"], "not-applicable");
    send(request(3, "open", &format!("{endpoint}?other")));
    assert!(answer()["error"].is_string());
    allow_head.send(()).unwrap();
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut id = 4;
    let opened = loop {
        send(request(id, "open", &endpoint));
        let reply = answer();
        assert_eq!(reply["id"], id);
        id += 1;
        if reply["result"].is_object() {
            break reply["result"].clone();
        }
        assert_eq!(reply["code"], "not-applicable");
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(10));
    };
    send(json!({"id":id, "op":"cancel", "request":1}));
    let pair = [answer(), answer()];
    assert!(
        pair.iter()
            .any(|reply| reply["id"] == 1 && reply["code"] == "cancelled")
    );
    assert!(
        pair.iter()
            .any(|reply| reply["id"] == id && reply["result"].is_object())
    );
    allow_body.send(()).unwrap();

    let relay = Url::parse(opened["url"].as_str().unwrap()).unwrap();
    let address = relay.socket_addrs(|| None).unwrap()[0];
    let mut output = TcpStream::connect_timeout(&address, Duration::from_secs(2)).unwrap();
    output
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    write!(
        output,
        "GET {} HTTP/1.1\r\nHost: {address}\r\nRange: bytes=0-4194303\r\n\r\n",
        relay.path()
    )
    .unwrap();
    let mut reply = Vec::new();
    output.read_to_end(&mut reply).unwrap();
    assert!(reply.starts_with(b"HTTP/1.1 206 "));
    let headers = reply
        .windows(4)
        .position(|bytes| bytes == b"\r\n\r\n")
        .unwrap();
    assert_eq!(&reply[headers + 4..], expected);
    proxy.set_nonblocking(true).unwrap();
    assert_eq!(
        proxy.accept().unwrap_err().kind(),
        std::io::ErrorKind::WouldBlock
    );
    upstream.join().unwrap();
    // EOF also proves the media process releases the fixture's HTTP connection.
    drop(input);
    assert!(process.wait().unwrap().success());
}
