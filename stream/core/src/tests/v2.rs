//! Loopback-only reference seeder. No discovery, external files or real media.
use super::*;
use crate::v2::{sha1, sha256};
use tokio::{net::TcpStream, time::sleep};

const PIECE: usize = 64 << 10;
const BLOCK: usize = 16 << 10;
// Keep the synthetic clients below the production session limit when the
// other loopback tests run in parallel.
static CLIENTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

fn string(value: impl AsRef<[u8]>) -> Vec<u8> {
    let bytes = value.as_ref();
    [format!("{}:", bytes.len()).as_bytes(), bytes].concat()
}

fn list(entries: Vec<Vec<u8>>) -> Vec<u8> {
    [b"l".as_slice(), &entries.concat(), b"e"].concat()
}

fn dict(mut entries: Vec<(&[u8], Vec<u8>)>) -> Vec<u8> {
    entries.sort_unstable_by_key(|(k, _)| *k);
    let mut data = vec![b'd'];
    for (k, v) in entries {
        data.extend(string(k));
        data.extend(v);
    }
    data.push(b'e');
    data
}

fn number(n: usize) -> Vec<u8> {
    format!("i{n}e").into_bytes()
}

fn root(hashes: &[[u8; 32]]) -> [u8; 32] {
    if hashes.len() == 1 {
        return hashes[0];
    }
    let (left, right) = hashes.split_at(hashes.len() / 2);
    sha256(&[root(left), root(right)].concat())
}

fn leaf(size: usize, hash: [u8; 32]) -> Vec<u8> {
    dict(vec![(
        b"",
        dict(vec![
            (b"length", number(size)),
            (b"pieces root", string(hash)),
        ]),
    )])
}

fn v1_file(name: &str, n: usize) -> Vec<u8> {
    let mut fields = vec![
        (b"length".as_slice(), number(n)),
        (b"path", list(vec![string(name)])),
    ];
    if name == "pad" {
        fields.push((b"attr", string("p")));
    }
    dict(fields)
}

struct Fixture {
    data: Vec<u8>,
    info: Vec<u8>,
    torrent: Vec<u8>,
    hashes: Vec<[u8; 32]>,
    file_root: [u8; 32],
    hybrid: bool,
}

impl Fixture {
    fn new(hybrid: bool, bad_v1: bool, salt: u8) -> Result<Self> {
        let mut data = if let Some(sample) = std::env::var_os("TOGATA_TEST_BT_SAMPLE") {
            std::fs::read(sample)?
        } else {
            let mut data: Vec<_> = (0..(PIECE * 6 + 123)).map(|i| (i % 239) as u8).collect();
            data[..16].copy_from_slice(b"\0\0\0\x10ftypisom\0\0\0\0");
            data
        };
        ensure!(data.len() > PIECE * 3);
        // Independent recursive block tree, including the empty subtrees
        // after the last (short) piece.
        let mut blocks: Vec<_> = data.chunks(BLOCK).map(sha256).collect();
        blocks.resize(blocks.len().next_power_of_two(), [0; 32]);
        let file_root = root(&blocks);
        let hashes: Vec<_> = blocks.chunks(PIECE / BLOCK).map(root).collect();
        let attachment = b"fixture";
        let tree = dict(vec![
            (b"a.txt", leaf(attachment.len(), sha256(attachment))),
            (b"movie.mp4", leaf(data.len(), file_root)),
        ]);
        let mut fields = vec![
            (b"file tree".as_slice(), tree),
            (b"meta version", number(2)),
            (b"name", string(format!("test-{salt}"))),
            (b"piece length", number(PIECE)),
            // Force a multi-block metadata exchange.
            (b"source", string(vec![salt; BLOCK + 7])),
        ];
        if hybrid {
            let mut bytes = attachment.to_vec();
            bytes.resize(PIECE, 0);
            bytes.append(&mut data);
            data = bytes[PIECE..].to_vec();
            let mut files = vec![
                v1_file("a.txt", attachment.len()),
                v1_file("pad", PIECE - attachment.len()),
                v1_file("movie.mp4", data.len()),
            ];
            let padded = bytes.len().next_multiple_of(PIECE);
            if padded != bytes.len() {
                files.push(v1_file("pad", padded - bytes.len()));
            }
            bytes.resize(padded, 0);
            let mut pieces = bytes.chunks(PIECE).map(sha1).collect::<Vec<_>>().concat();
            if bad_v1 {
                pieces[20] ^= 1;
            }
            fields.push((b"files", list(files)));
            fields.push((b"pieces", string(pieces)));
        }
        let info = dict(fields);
        let layer = hashes[..data.len().div_ceil(PIECE)].concat();
        let torrent = dict(vec![
            (b"info", info.clone()),
            (b"piece layers", dict(vec![(&file_root, string(layer))])),
        ]);
        Ok(Self {
            data,
            info,
            torrent,
            hashes,
            file_root,
            hybrid,
        })
    }

    fn magnet(&self) -> String {
        let mut magnet = format!(
            "magnet:?xt=urn:btmh:1220{}",
            hex::encode(sha256(&self.info))
        );
        if self.hybrid {
            magnet.push_str(&format!("&xt=urn:btih:{}", hex::encode(sha1(&self.info))));
        }
        magnet
    }

    fn identity(&self) -> Identity {
        manifest::MagnetInput::parse(&self.magnet(), false)
            .unwrap()
            .unwrap()
            .id
    }

    async fn accept(&self, listener: &TcpListener) -> Result<TcpStream> {
        let (mut socket, hello) = handshake::accept(listener).await?;
        ensure!(hello[28..48] == sha256(&self.info)[..20]);
        socket.write_all(&hello[..27]).await?;
        socket.write_all(&hello[27..]).await?;
        ensure!(frame(&mut socket).await?.starts_with(&[20, 0]));
        Ok(socket)
    }

    async fn send_metadata(&self, listener: &TcpListener) -> Result<()> {
        let mut socket = self.accept(listener).await?;
        let extension = dict(vec![
            (b"m", dict(vec![(b"ut_metadata", number(7))])),
            (b"metadata_size", number(self.info.len())),
        ]);
        write(&mut socket, &[&[20, 0][..], &extension].concat()).await?;
        let mut responses = vec![];
        for (i, payload) in self.info.chunks(BLOCK).enumerate() {
            let msg = frame(&mut socket).await?;
            let request = dict(vec![(b"msg_type", number(0)), (b"piece", number(i))]);
            ensure!(msg == [&[20, 7][..], &request].concat());
            let header = dict(vec![
                (b"msg_type", number(1)),
                (b"piece", number(i)),
                (b"total_size", number(self.info.len())),
            ]);
            responses.push([&[20, 1][..], &header, payload].concat());
        }
        for msg in responses.into_iter().rev() {
            write(&mut socket, &msg).await?;
        }
        Ok(())
    }

    async fn serve(&self, listener: &TcpListener, proof: bool, fault: Fault) -> Result<()> {
        let mut socket = self.accept(listener).await?;
        ensure!(frame(&mut socket).await? == [2]);
        let pieces = 1 + self.data.len().div_ceil(PIECE);
        let mut bits = vec![0xff; pieces.div_ceil(8)];
        if pieces % 8 != 0 {
            *bits.last_mut().unwrap() <<= 8 - pieces % 8;
        }
        write(&mut socket, &[&[5][..], &bits].concat()).await?;
        write(&mut socket, &[1]).await?;
        if proof {
            let request = frame(&mut socket).await?;
            ensure!(request.len() == 49 && request[0] == 21 && request[1..33] == self.file_root);
            ensure!(
                request[33..]
                    == [2u32, 0, self.hashes.len() as u32, 0]
                        .map(u32::to_be_bytes)
                        .concat()
            );
            let mut response = [&[22][..], &request[1..], &self.hashes.concat()].concat();
            if fault == Fault::Proof {
                response[49] ^= 1;
            }
            write(&mut socket, &response).await?;
            if fault == Fault::Proof {
                return Ok(());
            }
        }
        loop {
            let Ok(msg) = frame(&mut socket).await else {
                return Ok(());
            };
            ensure!(msg.len() == 13 && msg[0] == 6);
            let global = u32::from_be_bytes(msg[1..5].try_into()?) as usize;
            let begin = u32::from_be_bytes(msg[5..9].try_into()?) as usize;
            let len = u32::from_be_bytes(msg[9..13].try_into()?) as usize;
            ensure!(global > 0 && global < pieces && begin % BLOCK == 0 && len <= BLOCK);
            let start = (global - 1) * PIECE + begin;
            ensure!(start + len <= self.data.len() && begin + len <= PIECE);
            if global > 1 && fault == Fault::Stall {
                let mut tail = vec![];
                let _ = socket.read_to_end(&mut tail).await;
                return Ok(());
            }
            let mut block = [&[7][..], &msg[1..9], &self.data[start..start + len]].concat();
            if fault == Fault::Piece && begin == 0 {
                block[9] ^= 1;
            }
            write(&mut socket, &block).await?;
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Fault {
    None,
    Proof,
    Piece,
    Stall,
}

async fn write(socket: &mut TcpStream, msg: &[u8]) -> Result<()> {
    socket.write_u32(msg.len() as u32).await?;
    socket.write_all(msg).await?;
    Ok(())
}

async fn frame(socket: &mut TcpStream) -> Result<Vec<u8>> {
    let n = socket.read_u32().await? as usize;
    ensure!((1..=1024).contains(&n));
    let mut msg = vec![0; n];
    socket.read_exact(&mut msg).await?;
    Ok(msg)
}

struct Active(Value);

impl Active {
    fn open(cache: &std::path::Path, addr: SocketAddr, input: &str, probe: Option<u64>) -> Self {
        let result = ffi(
            json!({"op":"btOpen","input":input,"peer":addr,"folder":cache,"probe":probe.is_some(),"probe_bytes":probe}),
        );
        assert!(result["stream"].is_string());
        Self(result["stream"].clone())
    }
    fn status(&self) -> Value {
        ffi(json!({"op":"btStats","stream":self.0}))
    }
    async fn ready(&self) -> Result<Value> {
        timeout(Duration::from_secs(12), async {
            loop {
                let state = self.status();
                if state["failure"].is_string() || state["url"].is_string() {
                    break state;
                }
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .context("offline BT fixture timed out")
    }
}

impl Drop for Active {
    fn drop(&mut self) {
        ffi(json!({"op":"btClose","stream":self.0}));
    }
}

async fn roundtrip(hybrid: bool, local: bool, salt: u8) -> Result<()> {
    let _permit = CLIENTS.acquire().await?;
    let fixture = Arc::new(Fixture::new(hybrid, false, salt)?);
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let cache = tempfile::tempdir()?;
    let seed = tempfile::tempdir()?;
    let input = if local {
        let path = seed.path().join("fixture.torrent");
        std::fs::write(&path, &fixture.torrent)?;
        path.to_str().unwrap().to_owned()
    } else {
        fixture.magnet()
    };
    let f = fixture.clone();
    let task = tokio::spawn(async move {
        if !local {
            f.send_metadata(&listener).await?;
        }
        f.serve(&listener, !local, Fault::None).await
    });
    let session = Active::open(cache.path(), addr, &input, Some(64 << 20));
    let state = session.ready().await?;
    ensure!(
        state["failure"].is_null(),
        "BT failure: {}",
        state["failure"]
    );
    let url = state["url"].as_str().context("missing URL")?;
    assert_eq!(state["protocol"], "v2");
    assert_eq!(state["headerReady"], true);
    assert_eq!(state["verifiedPieces"], 1);
    assert_eq!(state["handshakes"], 1);
    assert_eq!(state["metadataStats"]["handshakes"], usize::from(!local));
    assert_eq!(state["payload"], PIECE);
    assert!(state["received"].as_u64().unwrap() > PIECE as u64);
    assert!(state["uploaded"].as_u64().unwrap() > 68);
    let audio = state["audioUrl"]
        .as_str()
        .context("missing independent audio URL")?;
    ensure!(audio != url && audio.split('/').nth(3) != url.split('/').nth(3));
    let (headers, bytes) = timeout(Duration::from_secs(2), range(audio, "10-127")).await??;
    ensure!(headers.starts_with("HTTP/1.1 206") && bytes == fixture.data[10..=127]);
    let (missing, bytes) = timeout(Duration::from_secs(2), range(audio, "65536-65547")).await??;
    ensure!(missing.starts_with("HTTP/1.1 503") && bytes.is_empty());
    let (bad, _) = range(&format!("{audio}?extra"), "0-2").await?;
    ensure!(bad.starts_with("HTTP/1.1 404"));
    assert_eq!(session.status()["received"], state["received"]);
    assert_eq!(session.status()["verifiedPieces"], 1);
    for (a, b) in [
        (0, 9),
        (fixture.data.len() - 127, fixture.data.len() - 1),
        (PIECE - 15, PIECE * 2 + 5),
    ] {
        let (headers, body) =
            timeout(Duration::from_secs(6), range(url, &format!("{a}-{b}"))).await??;
        ensure!(
            headers.starts_with("HTTP/1.1 206") && body == fixture.data[a..=b],
            "range mismatch"
        );
    }
    let (headers, bytes) = timeout(Duration::from_secs(2), range(audio, "65524-65551")).await??;
    ensure!(headers.starts_with("HTTP/1.1 206") && bytes == fixture.data[65524..=65551]);
    let (head, _) = range(url, &format!("{}-", fixture.data.len())).await?;
    ensure!(head.starts_with("HTTP/1.1 416"));
    let (head, _) = range(&format!("{url}?x"), "1-2").await?;
    ensure!(head.starts_with("HTTP/1.1 404"));
    if std::env::var_os("TOGATA_TEST_BT_SAMPLE").is_some()
        && let Some(ffmpeg) = std::env::var_os("TOGATA_TEST_FFMPEG")
    {
        let output = std::process::Command::new(ffmpeg)
            .args([
                "-nostdin",
                "-v",
                "error",
                "-rw_timeout",
                "10000000",
                "-ss",
                "2",
                "-i",
                url,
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
        let stats = session.status();
        ensure!(
            output.status.success() && output.stdout.len() == 32 * 32 * 3,
            "decode failed (status {:?}, pieces {}, connections {}, failure {})",
            output.status.code(),
            stats["verifiedPieces"],
            stats["tcpConnections"],
            stats["failure"]
        );
    }
    ensure!(ffi(json!({"op":"btKeep","stream":session.0}))["error"].is_null());
    drop(session);
    timeout(Duration::from_secs(4), task).await???;
    if !local {
        ensure!(RECENT.lock().unwrap().contains_key(&fixture.identity()));
        // btKeep may reuse the authenticated info, never unchecked video.
        let next = TcpListener::bind("127.0.0.1:0").await?;
        let resumed = Active::open(cache.path(), next.local_addr()?, &input, None);
        let worker = tokio::spawn(async move { fixture.serve(&next, true, Fault::None).await });
        let status = resumed.ready().await?;
        assert_eq!(status["metadataStats"]["handshakes"], 0);
        assert_eq!(status["verifiedPieces"], 1);
        assert_eq!(status["headerReady"], true);
        drop(resumed);
        timeout(Duration::from_secs(4), worker).await???;
    }
    timeout(Duration::from_secs(4), async {
        while cache.path().read_dir().unwrap().next().is_some() {
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v2_file_verified_range_decode_and_cleanup() -> Result<()> {
    roundtrip(false, true, 1).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v2_magnet_metadata_proof_and_decode() -> Result<()> {
    roundtrip(false, false, 2).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn hybrid_magnet_dual_hash_padding_range_and_decode() -> Result<()> {
    roundtrip(true, false, 3).await
}

#[test]
fn full_identity_tree_and_merkle_validation() -> Result<()> {
    let fixture = Fixture::new(true, false, 5)?;
    let safety = safety::MediaSafety::new()?;
    let check = |data: &[u8], id| manifest::validate_request(data, id, vec![], &safety);
    let video = check(&fixture.torrent, Some(fixture.identity()))?;
    assert_eq!(video.name, "movie.mp4");
    assert_eq!(video.v2.as_ref().unwrap().first, 1);
    check(&video.torrent, Some(fixture.identity()))?;
    let Identity::V2 { mut hash, v1 } = fixture.identity() else {
        unreachable!()
    };
    let mut wrong = v1.unwrap();
    wrong.0[0] ^= 1;
    ensure!(
        check(
            &fixture.torrent,
            Some(Identity::V2 {
                hash,
                v1: Some(wrong)
            })
        )
        .is_err()
    );
    hash[31] ^= 1;
    let mismatch = Identity::V2 { hash, v1 };
    ensure!(mismatch.wire() == fixture.identity().wire() && mismatch != fixture.identity());
    ensure!(check(&fixture.torrent, Some(mismatch)).is_err());
    let mut bad = fixture.torrent.clone();
    let pos = bad.len() - 3;
    bad[pos] ^= 1;
    ensure!(check(&bad, None).is_err());
    ensure!(check(&dict(vec![(b"info", fixture.info.clone())]), None).is_err());
    for invalid in [b"../xx.mp4".as_slice(), b"CON.x.mp4", b"mov/e.mp4"] {
        let mut bad = fixture.torrent.clone();
        let pos = bad.windows(9).position(|s| s == b"movie.mp4").unwrap();
        bad[pos..pos + 9].copy_from_slice(invalid);
        ensure!(check(&bad, None).is_err());
    }
    let mut bad = fixture.torrent.clone();
    let last = bad.windows(9).rposition(|s| s == b"movie.mp4").unwrap();
    bad[last] ^= 1;
    ensure!(check(&bad, None).is_err());
    for suffix in [
        format!("&xt=urn:btmh:1220{}", "f".repeat(64)),
        "&xt=urn:btmh:122012".into(),
        "&xt=urn:btmh:1111".into(),
    ] {
        ensure!(manifest::MagnetInput::parse(&(fixture.magnet() + &suffix), false).is_err());
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rejects_tampered_proof_payload_and_hybrid_v1_without_fallback() -> Result<()> {
    let _permit = CLIENTS.acquire().await?;
    for (bad_v1, fault) in [
        (false, Fault::Proof),
        (false, Fault::Piece),
        (true, Fault::None),
    ] {
        let fixture = Fixture::new(bad_v1, bad_v1, 6)?;
        let cache = tempfile::tempdir()?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let session = Active::open(
            cache.path(),
            listener.local_addr()?,
            &fixture.magnet(),
            None,
        );
        timeout(Duration::from_secs(5), fixture.send_metadata(&listener)).await??;
        timeout(
            Duration::from_secs(5),
            fixture.serve(&listener, true, fault),
        )
        .await??;
        let state = session.ready().await?;
        ensure!(
            state["failure"].is_string() && state["url"].is_null() && state["verifiedPieces"] == 0
        );
        ensure!(state["handshakes"] == 1 && state["headerReady"] == false);
        ensure!(
            timeout(Duration::from_millis(100), listener.accept())
                .await
                .is_err()
        );
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v2_seek_interrupts_stalled_piece_and_reconnects() -> Result<()> {
    let _permit = CLIENTS.acquire().await?;
    let fixture = Arc::new(Fixture::new(false, false, 7)?);
    let cache = tempfile::tempdir()?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let session = Active::open(
        cache.path(),
        listener.local_addr()?,
        &fixture.magnet(),
        None,
    );
    let f = fixture.clone();
    let task = tokio::spawn(async move {
        f.send_metadata(&listener).await?;
        f.serve(&listener, true, Fault::Stall).await?;
        f.serve(&listener, false, Fault::None).await
    });
    let state = session.ready().await?;
    let url = state["url"].as_str().context("no playback URL")?.to_owned();
    let stalled = tokio::spawn({
        let url = url.clone();
        async move { range(&url, "65536-65543").await }
    });
    let ticket = timeout(Duration::from_secs(3), async {
        loop {
            let ticket = ffi(json!({"op":"btSeekArm","stream":session.0}))["ticket"].clone();
            if ticket.is_u64() {
                break ticket;
            }
            sleep(Duration::from_millis(20)).await;
        }
    })
    .await?;
    let audio = state["audioUrl"]
        .as_str()
        .context("missing cached reader")?;
    let (headers, bytes) = timeout(Duration::from_secs(2), range(audio, "22-59")).await??;
    ensure!(headers.starts_with("HTTP/1.1 206") && bytes == fixture.data[22..=59]);
    let (headers, _) = timeout(Duration::from_secs(2), range(audio, "65536-65542")).await??;
    ensure!(headers.starts_with("HTTP/1.1 503"));
    assert_eq!(
        ffi(json!({"op":"btSeekArm","stream":session.0}))["ticket"],
        ticket
    );
    assert_eq!(
        ffi(json!({"op":"btSeek","stream":session.0,"ticket":ticket}))["interrupted"],
        true
    );
    let _ = timeout(Duration::from_secs(3), stalled).await?;
    let actual = timeout(Duration::from_secs(4), range(&url, "131072-131084")).await??;
    ensure!(actual.1 == fixture.data[131072..=131084]);
    drop(session);
    timeout(Duration::from_secs(3), task).await???;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn probe_hard_limit_covers_both_protocols_before_metadata() -> Result<()> {
    let _permit = CLIENTS.acquire().await?;
    let fixture = Fixture::new(false, false, 8)?;
    for input in [
        fixture.magnet(),
        format!("magnet:?xt=urn:btih:{}", "b".repeat(40)),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let cache = tempfile::tempdir()?;
        let session = Active::open(cache.path(), listener.local_addr()?, &input, Some(17));
        let (mut socket, reply) =
            timeout(Duration::from_secs(5), handshake::accept(&listener)).await??;
        socket.write_all(&reply).await?;
        let state = session.ready().await?;
        assert_eq!(state["received"], 17);
        assert_eq!(state["payload"], 0);
        assert_eq!(state["probeLimit"], true);
        assert_eq!(state["failureCode"], "bt-probe-limit");
        assert!(state["url"].is_null());
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v2_quota_revokes_active_range_at_exact_byte() -> Result<()> {
    let _permit = CLIENTS.acquire().await?;
    let fixture = Fixture::new(false, false, 9)?;
    let cache = tempfile::tempdir()?;
    let seed = tempfile::tempdir()?;
    let path = seed.path().join("probe.torrent");
    std::fs::write(&path, &fixture.torrent)?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let limit = PIECE as u64 + 350;
    let session = Active::open(
        cache.path(),
        listener.local_addr()?,
        path.to_str().unwrap(),
        Some(limit),
    );
    let task = tokio::spawn(async move { fixture.serve(&listener, false, Fault::None).await });
    let first = session.ready().await?;
    let url = first["url"].as_str().context("first piece must fit")?;
    assert!(first["received"].as_u64().unwrap() < limit);
    let _ = timeout(Duration::from_secs(3), range(url, "65536-65543")).await?;
    let state = timeout(Duration::from_secs(3), async {
        loop {
            let state = session.status();
            if state["failure"].is_string() {
                break state;
            }
            sleep(Duration::from_millis(10)).await;
        }
    })
    .await?;
    assert_eq!(state["received"], limit);
    assert_eq!(state["payload"], PIECE);
    assert_eq!(state["verifiedPieces"], 1);
    assert_eq!(state["probeLimit"], true);
    assert_eq!(state["failureCode"], "bt-probe-limit");
    assert!(state["url"].is_null() && state["audioUrl"].is_null());
    let _ = timeout(Duration::from_secs(3), task).await??;
    Ok(())
}

#[test]
fn v2_short_file_minimal_tree_and_invalid_versions() -> Result<()> {
    let data = vec![61; BLOCK + 79];
    let expected = root(&data.chunks(BLOCK).map(sha256).collect::<Vec<_>>());
    let tree = dict(vec![(b"movie.mp4", leaf(data.len(), expected))]);
    let build = |version, n, private| {
        dict(vec![(
            b"info",
            dict(vec![
                (b"file tree", tree.clone()),
                (b"meta version", number(version)),
                (b"name", string("movie.mp4")),
                (b"piece length", number(n)),
                (b"private", number(private)),
            ]),
        )])
    };
    let safety = safety::MediaSafety::new()?;
    let check = |data: &[u8]| manifest::validate_request(data, None, vec![], &safety);
    let video = check(&build(2, PIECE, 0))?;
    let layout = video.v2.unwrap();
    assert!(layout.layer.is_none());
    layout.verify(0, &data, expected)?;
    ensure!(layout.verify(0, &data, [0; 32]).is_err());
    ensure!(check(&build(1, PIECE, 0)).is_err());
    ensure!(check(&build(2, PIECE, 1)).is_err());
    ensure!(check(&build(2, PIECE - 1, 0)).is_err());
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn hybrid_local_file_dual_hash_and_decode() -> Result<()> {
    roundtrip(true, true, 10).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn v2_negotiation_once_only_after_zero_reply_and_with_shared_budget() -> Result<()> {
    let _permit = CLIENTS.acquire().await?;
    let fixture = Fixture::new(false, false, 11)?;
    let seed = tempfile::tempdir()?;
    let path = seed.path().join("hello.torrent");
    std::fs::write(&path, &fixture.torrent)?;
    for metadata in [false, true] {
        let input = if metadata {
            fixture.magnet()
        } else {
            path.to_str().unwrap().to_owned()
        };
        for mode in ["eof", "partial", "wrong"] {
            let listener = TcpListener::bind("127.0.0.1:0").await?;
            let cache = tempfile::tempdir()?;
            let limit = if mode == "eof" { 23 } else { 1024 };
            let session = Active::open(cache.path(), listener.local_addr()?, &input, Some(limit));
            let (mut socket, mut hello) =
                timeout(Duration::from_secs(5), handshake::accept(&listener)).await??;
            ensure!(hello[28..48] == sha256(&fixture.info)[..20]);
            match mode {
                "partial" => socket.write_all(&hello[..37]).await?,
                "wrong" => {
                    hello[28] ^= 1;
                    socket.write_all(&hello).await?;
                }
                _ => {}
            }
            socket.shutdown().await?;
            drop(socket);
            if mode == "eof" {
                // Only check that the standard library's retry uses the same
                // byte budget. No peer negotiation is implemented by the test.
                let (mut again, _) = timeout(Duration::from_secs(4), listener.accept()).await??;
                timeout(Duration::from_secs(3), again.read_exact(&mut [0; 96])).await??;
                again.write_all(&[1; 30]).await?;
            }
            let state = session.ready().await?;
            let counts = if metadata {
                &state["metadataStats"]
            } else {
                &state
            };
            let retry = usize::from(mode == "eof");
            assert_eq!(counts["tcpConnections"], 1 + retry);
            assert_eq!(counts["negotiationAttempts"], retry);
            assert_eq!(counts["handshakes"], 0);
            match mode {
                "eof" => {
                    assert_eq!(state["received"], 23);
                    assert_eq!(state["probeLimit"], true);
                    assert_eq!(counts["handshakeEof"], 1);
                }
                "partial" => assert_eq!(counts["handshakePartial"], 1),
                _ => assert_eq!(counts["handshakeRejected"], 1),
            }
            ensure!(
                state["url"].is_null()
                    && state["audioUrl"].is_null()
                    && state["failure"].is_string()
            );
            ensure!(
                timeout(Duration::from_millis(100), listener.accept())
                    .await
                    .is_err()
            );
        }
    }
    Ok(())
}
