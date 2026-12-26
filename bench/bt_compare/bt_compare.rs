//! Compiled only in a disposable copy of core as tests::bt_compare.
use super::*;
use std::collections::VecDeque;
use std::io::Write;
use std::process::{Command, Stdio};
use std::sync::atomic::AtomicUsize;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::net::TcpStream;
use tokio::sync::{Notify, mpsc};
use tokio::time::{sleep, sleep_until};

const MIB: usize = 1 << 20;
const PIECE: usize = MIB / 4;
const CHUNK: usize = MIB / 8;
const SEEK: usize = 48 * MIB;
const SIZE: usize = 94 * MIB;
static BACKUP: Mutex<Option<SocketAddr>> = Mutex::new(None);
static SENT: AtomicUsize = AtomicUsize::new(0);
static CANCELS: AtomicUsize = AtomicUsize::new(0);
static TARGET_REQUESTED: AtomicBool = AtomicBool::new(false);
static BLOCKED: Notify = Notify::const_new();

// Called from the temporary, cfg(test)-only injection point. Only the
// addresses of our own already-bound TCP listeners can enter the test.
pub(crate) fn with_backup(mut peers: Vec<SocketAddr>) -> Vec<SocketAddr> {
    assert_eq!(peers.len(), 1);
    peers.extend(*BACKUP.lock().unwrap());
    assert!(peers.iter().all(|a| a.ip().is_loopback()));
    peers
}

#[derive(Clone, Copy)]
struct Link {
    delay_ms: u64,
    kib_s: usize,
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum Role {
    Full,
    Stuck,
    Backup,
}

#[derive(Clone, Copy)]
struct Block {
    at: Instant,
    offset: usize,
    len: usize,
}

async fn seed(listener: TcpListener, video: Arc<Vec<u8>>, link: Link, role: Role) -> Result<()> {
    let (mut socket, mut hello) = handshake::accept(&listener).await?;
    hello[20..28].fill(0); // no extensions, including peer exchange
    hello[67] = if role == Role::Backup { b'B' } else { b'A' };
    let delay = Duration::from_millis(link.delay_ms);
    sleep(delay).await;
    socket.write_all(&hello).await?;
    // The alternate starts serving only after the first peer has actually
    // received a request for piece 0, avoiding a race between handshakes.
    if role == Role::Backup {
        BLOCKED.notified().await;
        sleep(Duration::from_millis(100)).await;
    }
    let mut flags = vec![0xff; SIZE / PIECE / 8];
    if role != Role::Full {
        // Do not prefetch the entire sequential test while waiting for
        // the stuck piece. Only piece 0 is available until takeover.
        flags.fill(0);
        flags[0] = 0x80;
    }
    let mut welcome = ((flags.len() + 1) as u32).to_be_bytes().to_vec();
    welcome.push(5);
    welcome.extend(flags);
    welcome.extend([0, 0, 0, 1, 1]); // unchoke
    socket.write_all(&welcome).await?;
    let (mut read, mut write) = socket.split();
    let (tx, mut rx) = mpsc::channel::<(bool, Block)>(512);
    let receive = async move {
        loop {
            let len = read.read_u32().await? as usize;
            ensure!(len <= 1024);
            let mut msg = [0u8; 1024];
            read.read_exact(&mut msg[..len]).await?;
            if !matches!(msg[0], 6 | 8) {
                continue;
            }
            ensure!(len == 13);
            let word = |i| u32::from_be_bytes(msg[i..i + 4].try_into().unwrap()) as usize;
            let offset = word(1) * PIECE + word(5);
            let len = word(9);
            ensure!(len > 0 && len <= 16384 && offset + len <= SIZE);
            let cancel = msg[0] == 8;
            if cancel {
                CANCELS.fetch_add(1, Ordering::Relaxed);
            } else if (SEEK..SEEK + PIECE).contains(&offset) {
                TARGET_REQUESTED.store(true, Ordering::Relaxed);
            }
            if role == Role::Stuck {
                ensure!(offset < PIECE);
                if !cancel {
                    BLOCKED.notify_one();
                }
                continue;
            }
            tx.send((
                cancel,
                Block {
                    at: Instant::now(),
                    offset,
                    len,
                },
            ))
            .await?;
        }
    };
    // Latency is per request, bandwidth is shared by all queued replies.
    // Read requests and CANCELs while waiting instead of serialising RTTs.
    let serve = async move {
        let mut pending = VecDeque::<Block>::new();
        let mut available = Instant::now();
        let mut announce_rest = role == Role::Backup;
        loop {
            let due = pending.front().map(|b| {
                let cost = Duration::from_secs_f64(b.len as f64 / (link.kib_s * 1024) as f64);
                available.max(b.at + delay) + cost
            });
            tokio::select! {
                event = rx.recv() => {
                    let (cancel, b) = event.context("peer disconnected")?;
                    if cancel {
                        pending.retain(|p| p.offset != b.offset || p.len != b.len);
                    } else {
                        ensure!(pending.len() < 2048);
                        pending.push_back(b);
                    }
                }
                _ = sleep_until(due.unwrap_or(available).into()), if due.is_some() => {
                    let b = pending.pop_front().unwrap();
                    let mut reply = Vec::with_capacity(13 + b.len);
                    reply.extend(((b.len + 9) as u32).to_be_bytes());
                    reply.push(7);
                    reply.extend(((b.offset / PIECE) as u32).to_be_bytes());
                    reply.extend(((b.offset % PIECE) as u32).to_be_bytes());
                    reply.extend(&video[b.offset..b.offset + b.len]);
                    if announce_rest && b.offset + b.len == PIECE {
                        announce_rest = false;
                        for index in 1..SIZE / PIECE {
                            reply.extend([0, 0, 0, 5, 4]); // HAVE
                            reply.extend((index as u32).to_be_bytes());
                        }
                    }
                    write.write_all(&reply).await?;
                    SENT.fetch_add(b.len, Ordering::Relaxed);
                    available = due.unwrap();
                }
            }
        }
    };
    tokio::select! { r = receive => r, r = serve => r }
}

fn elapsed_ms(start: Instant) -> f64 {
    start.elapsed().as_secs_f64() * 1000.
}

// Only the bytes just read through Togata's local media endpoint go to
// FFmpeg. Never put the private playback URL in argv, logs or the report.
fn decode(prefix: Vec<u8>, start: Instant) -> Result<f64> {
    let mut child = Command::new(std::env::var_os("TOGATA_TEST_FFMPEG").unwrap())
        .args([
            "-nostdin",
            "-v",
            "error",
            "-protocol_whitelist",
            "pipe",
            "-f",
            "mpegts",
            "-probesize",
            "524288",
            "-analyzeduration",
            "1",
            "-threads",
            "1",
            "-i",
            "pipe:0",
            "-map",
            "0:v:0",
            "-frames:v",
            "1",
            "-vf",
            "scale=32:32",
            "-pix_fmt",
            "rgb24",
            "-threads",
            "1",
            "-f",
            "rawvideo",
            "pipe:1",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let fed = child.stdin.take().unwrap().write_all(&prefix);
    let output = child.wait_with_output()?;
    if let Err(e) = fed {
        ensure!(e.kind() == std::io::ErrorKind::BrokenPipe);
    }
    ensure!(output.status.success() && output.stdout.len() == 32 * 32 * 3);
    Ok(elapsed_ms(start))
}

struct Span {
    first_ms: f64,
    frame_ms: f64,
    mib_s: f64,
    peer_mib_s: f64,
    socket: BufReader<TcpStream>,
}

async fn consume(
    url: &str,
    video: &[u8],
    from: usize,
    count_mib: usize,
    start: Instant,
) -> Result<Span> {
    let (host, path) = url
        .strip_prefix("http://")
        .and_then(|v| v.split_once('/'))
        .context("invalid endpoint")?;
    let address: SocketAddr = host.parse()?;
    ensure!(address.ip().is_loopback());
    let mut socket = BufReader::new(TcpStream::connect(address).await?);
    let get = format!(
        "GET /{path} HTTP/1.1\r\nHost: {host}\r\nRange: bytes={from}-\r\nConnection: close\r\n\r\n"
    );
    socket.get_mut().write_all(get.as_bytes()).await?;
    let mut headers = String::new();
    while !headers.ends_with("\r\n\r\n") {
        ensure!(headers.len() < 8192 && socket.read_line(&mut headers).await? > 0);
    }
    ensure!(headers.starts_with("HTTP/1.1 206"));
    ensure!(headers.to_ascii_lowercase().contains(&format!(
        "content-range: bytes {from}-{}/{SIZE}\r\n",
        SIZE - 1
    )));
    let mut buf = vec![0; MIB];
    let mut first_ms = 0.;
    let mut decode_task = None;
    let mut steady = None;
    for pos in (0..(count_mib + 1) * MIB).step_by(CHUNK) {
        let i = pos % MIB;
        let block = &mut buf[i..i + CHUNK];
        socket.read_exact(block).await?;
        ensure!(
            block == &video[from + pos..from + pos + CHUNK],
            "misdirected media bytes"
        );
        match pos + CHUNK {
            CHUNK => first_ms = elapsed_ms(start),
            n if n == MIB / 2 => {
                let prefix = buf[..n].to_vec();
                decode_task = Some(tokio::task::spawn_blocking(move || decode(prefix, start)));
            }
            MIB => steady = Some((Instant::now(), SENT.load(Ordering::Relaxed))),
            _ => {}
        }
    }
    let (begin, before) = steady.unwrap();
    let duration = begin.elapsed().as_secs_f64();
    let mib_s = count_mib as f64 / duration;
    let peer_mib_s = (SENT.load(Ordering::Relaxed) - before) as f64 / MIB as f64 / duration;
    let frame_ms = decode_task.unwrap().await??;
    Ok(Span {
        first_ms,
        frame_ms,
        mib_s,
        peer_mib_s,
        socket,
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cold_playback() -> Result<()> {
    let scenario = std::env::var("BT_SCENARIO")?;
    let (delay_ms, kib_s) = match scenario.as_str() {
        "stable" | "stalled" => (32, 8192),
        "slow" => (120, 1536),
        "high_bdp" => (140, 24576),
        _ => anyhow::bail!("invalid profile"),
    };
    let link = Link { delay_ms, kib_s };
    let sample = PathBuf::from(std::env::var_os("BT_FIXTURE").unwrap());
    let video = Arc::new(std::fs::read(&sample)?);
    ensure!(video.len() == SIZE);
    let cache = tempfile::tempdir()?;
    let first = TcpListener::bind("127.0.0.1:0").await?;
    let peer = first.local_addr()?;
    let mut workers = JoinSet::new();
    let stalled = scenario == "stalled";
    if stalled {
        let other = TcpListener::bind("127.0.0.1:0").await?;
        *BACKUP.lock().unwrap() = Some(other.local_addr()?);
        workers.spawn(seed(other, video.clone(), link, Role::Backup));
    }
    workers.spawn(seed(
        first,
        video.clone(),
        link,
        if stalled { Role::Stuck } else { Role::Full },
    ));
    let open = json!({"op":"btOpen", "input":sample.with_extension("torrent"), "peer":peer, "folder":cache.path()});
    let start = Instant::now();
    let stream = ffi(open)["stream"].clone();
    ensure!(stream.is_string());
    let play = async {
        let stats = loop {
            let state = ffi(json!({"op":"btStats", "stream":stream}));
            ensure!(state["failure"].is_null(), "open failed");
            if state["url"].is_string() {
                break state;
            }
            sleep(Duration::from_millis(4)).await;
        };
        let ready_ms = elapsed_ms(start);
        ensure!(stats["headerReady"] == true && stats["bytes"] == SIZE);
        ensure!(stats["metadataStats"]["tcpConnections"] == 0);
        let url = stats["url"].as_str().unwrap();
        let head = consume(url, &video, 0, 8, start).await?;
        ensure!(
            !TARGET_REQUESTED.load(Ordering::Relaxed),
            "seek target already requested"
        );
        let jump = Instant::now();
        let ticket = ffi(json!({"op":"btSeekArm","stream":stream}))["ticket"].clone();
        let interrupted = ticket.is_u64()
            && ffi(json!({"op":"btSeek","stream":stream,"ticket":ticket}))["interrupted"] == true;
        drop(head.socket);
        let tail = consume(url, &video, SEEK, 4, jump).await?;
        let total_ms = elapsed_ms(start);
        ensure!(TARGET_REQUESTED.load(Ordering::Relaxed));
        let sent = SENT.load(Ordering::Relaxed);
        let final_stats = ffi(json!({"op":"btStats","stream":stream}));
        ensure!(final_stats["failure"].is_null());
        ensure!(final_stats["handshakes"] == if stalled { 2 } else { 1 });
        Ok::<_, anyhow::Error>(json!({
            "scenario":scenario, "limit_kib_s":kib_s, "delay_ms":delay_ms,
            "ready_ms":ready_ms, "first_ms":head.first_ms, "frame_ms":head.frame_ms,
            "sequential_mib_s":head.mib_s, "seek_ms":tail.first_ms, "seek_frame_ms":tail.frame_ms,
            "after_seek_mib_s":tail.mib_s, "total_ms":total_ms, "effective_mib_s":14000./total_ms,
            "read_bytes":14*MIB, "peer_bytes":sent, "interrupted":interrupted,
            "peer_sequential_mib_s":head.peer_mib_s, "peer_after_seek_mib_s":tail.peer_mib_s,
            "cancels":CANCELS.load(Ordering::Relaxed),
        }))
    };
    let result = tokio::select! {
        outcome = timeout(Duration::from_secs(35), play) => outcome.context("transfer timed out").and_then(|r| r),
        _ = workers.join_next() => Err(anyhow::anyhow!("test peer stopped prematurely")),
    };
    ffi(json!({"op":"btClose", "stream":stream}));
    workers.shutdown().await;
    timeout(Duration::from_secs(5), async {
        while cache.path().read_dir()?.next().is_some() {
            sleep(Duration::from_millis(20)).await;
        }
        Ok::<_, anyhow::Error>(())
    })
    .await??;
    println!("BT_ROW {}", result?);
    Ok(())
}
