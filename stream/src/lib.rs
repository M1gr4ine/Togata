mod cache;
mod captions;
#[cfg(feature = "fixture")]
mod file;
#[cfg(feature = "fixture")]
mod fixture;
mod hls;
pub mod mobile;
mod net;
#[cfg(windows)]
mod pac;
mod probe;
mod protection;
mod relay;
mod transport;
#[cfg(any(target_vendor = "apple", test))]
mod vpn_apple;
#[cfg(windows)]
mod vpn_windows;

use std::collections::HashMap;
use std::io::{BufRead, Write};
#[cfg(feature = "fixture")]
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Clone)]
struct Failure {
    code: &'static str,
    message: Arc<str>,
}

impl Failure {
    fn new(code: &'static str, message: impl Into<Arc<str>>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    fn classify(error: anyhow::Error) -> Self {
        if let Some(failure) = error.downcast_ref::<Self>() {
            return failure.clone();
        }
        if Self::blocked(&error) {
            return Self::new("policy-blocked", error.to_string());
        }
        Self::new("failed", error.to_string())
    }

    fn blocked(error: &anyhow::Error) -> bool {
        error.is::<net::PolicyBlocked>()
            || error.is::<net::FakeIpError>()
            || error
                .downcast_ref::<Self>()
                .is_some_and(|failure| failure.code == "policy-blocked")
    }
}

impl std::fmt::Display for Failure {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str(&self.message)
    }
}

impl std::error::Error for Failure {}

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Info {
    width: u32,
    height: u32,
    seconds: f64,
    codec: String,
    measured: bool,
    tiers: Vec<u32>,
    measured_tiers: Vec<u32>,
    declared_width: u32,
    declared_height: u32,
    master_revision: String,
    resets: u32,
    kbps: u32,
    latency_ms: u128,
    subtitles: Vec<Subtitle>,
}

#[derive(Clone, Debug, Serialize)]
struct Subtitle {
    url: String,
    label: String,
    language: String,
    forced: bool,
    default: bool,
    cc: bool,
}

fn quality(width: u32, height: u32) -> u32 {
    if width >= 7680 || height >= 4320 {
        4320
    } else if width >= 3840 || height >= 2160 {
        2160
    } else if height >= 1440 {
        1440
    } else if width >= 1920 || height >= 1072 {
        1080
    } else if width >= 1280 || height >= 720 {
        720
    } else if height > 0 {
        height
    } else if width > 0 {
        480
    } else {
        0
    }
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Hls,
    File,
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Operation {
    Check {
        url: String,
        target: u32,
        kind: Kind,
        #[serde(flatten)]
        mode: protection::Plan,
    },
    Warm {
        url: String,
        target: u32,
        kind: Kind,
        #[serde(flatten)]
        mode: protection::Plan,
    },
    Open {
        url: String,
        target: u32,
        kind: Kind,
        #[serde(flatten)]
        mode: protection::Plan,
    },
    Seek {
        stream: String,
        seconds: f64,
        #[serde(default)]
        cached: bool,
    },
    Buffer {
        stream: String,
        seconds: f64,
        speed: f64,
    },
    Close {
        stream: String,
    },
    Cancel {
        request: i64,
    },
    #[serde(rename = "networkChanged")]
    NetworkChanged,
    Shutdown,
}

#[derive(Debug, Deserialize)]
struct Request {
    id: i64,
    #[serde(flatten)]
    operation: Operation,
}

struct Service {
    hls: Arc<hls::Hls>,
    file_probe: probe::FileProbe,
    #[cfg(feature = "fixture")]
    file: Arc<file::Files>,
    relays: tokio::sync::Mutex<HashMap<String, Arc<relay::Relay>>>,
    output: mpsc::UnboundedSender<Value>,
}

impl Service {
    async fn run(
        self: Arc<Self>,
        operation: Operation,
        cancel: CancellationToken,
    ) -> Result<Value> {
        let (url, target, kind, mode, warm, open) = match operation {
            Operation::Check {
                url,
                target,
                kind,
                mode,
            } => (url, target, kind, mode, false, false),
            Operation::Warm {
                url,
                target,
                kind,
                mode,
            } => (url, target, kind, mode, true, false),
            Operation::Open {
                url,
                target,
                kind,
                mode,
            } => (url, target, kind, mode, false, true),
            Operation::Seek {
                stream,
                seconds,
                cached,
            } => {
                ensure!(seconds.is_finite() && seconds >= 0.0, "无效的跳转时间。");
                let relays = self.relays.lock().await;
                let relay = relays.get(&stream).context("播放流已经关闭。")?;
                relay.seek(seconds, cached);
                return Ok(json!({}));
            }
            Operation::Buffer {
                stream,
                seconds,
                speed,
            } => {
                let relays = self.relays.lock().await;
                let relay = relays.get(&stream).context("播放流已经关闭。")?;
                relay.buffer(seconds, speed)?;
                return Ok(json!({}));
            }
            Operation::Close { stream } => {
                if let Some(relay) = self.relays.lock().await.remove(&stream) {
                    relay.close();
                }
                return Ok(json!({}));
            }
            Operation::NetworkChanged => {
                self.hls.origin.network_changed()?;
                for relay in self.relays.lock().await.values() {
                    relay.network_changed();
                }
                return Ok(json!({}));
            }
            Operation::Cancel { .. } | Operation::Shutdown => unreachable!("control operation"),
        };
        ensure!(
            matches!(target, 0 | 720 | 1080 | 1440 | 2160),
            "画质档位无效。"
        );
        let started = std::time::Instant::now();
        let (media, mut info) = match kind {
            Kind::Hls => {
                let movie = self.hls.check(&url, target, mode).await?;
                if warm {
                    self.hls.warm(movie.clone()).await?;
                }
                (
                    relay::Media::Hls(self.hls.clone(), movie.clone()),
                    movie.info.clone(),
                )
            }
            Kind::File => {
                if !warm && !open {
                    let mut info = self.file_probe.check(&url, mode).await?;
                    info.latency_ms = started.elapsed().as_millis();
                    return Ok(serde_json::to_value(info)?);
                }
                #[cfg(feature = "fixture")]
                {
                    let movie = self.file.check(&url, mode, open).await?;
                    if warm {
                        movie.warm().await?;
                    }
                    let info = movie.info();
                    (relay::Media::File(self.file.clone(), movie), info)
                }
                #[cfg(not(feature = "fixture"))]
                {
                    // The caller opens the direct URL only on this status.
                    net::resolve(&url, None)?;
                    return Err(Failure::new("not-applicable", "单文件使用原媒体地址。").into());
                }
            }
        };
        info.latency_ms = started.elapsed().as_millis();
        if !open {
            return Ok(serde_json::to_value(info)?);
        }
        let relay = relay::Relay::open(media, self.output.clone()).await?;
        let mut relays = self.relays.lock().await;
        if cancel.is_cancelled() {
            relay.close();
            return Err(Failure::new("cancelled", "请求已取消。").into());
        }
        ensure!(relays.len() < 8, "活动播放流过多，请先关闭不用的流。");
        relay.decorate(&mut info);
        let mut response = serde_json::to_value(info)?;
        response["stream"] = json!(relay.handle());
        response["url"] = json!(relay.url());
        relays.insert(relay.handle().to_owned(), relay.clone());
        relay.start();
        Ok(response)
    }
}

fn failed(id: i64, failure: Failure) -> Value {
    json!({ "id": id, "code": failure.code, "error": failure.message.as_ref() })
}

fn respond(output: &mpsc::UnboundedSender<Value>, value: Value) -> bool {
    output.send(value).is_ok()
}

struct Settings {
    #[cfg(feature = "fixture")]
    fixture: Option<PathBuf>,
    #[cfg(feature = "fixture")]
    fixture_range: Option<fixture::RangeFixture>,
    #[cfg(feature = "fixture")]
    fixture_delay: u64,
    #[cfg(feature = "fixture")]
    fixture_stall: bool,
    #[cfg(feature = "fixture")]
    fixture_trace: bool,
}

impl Settings {
    #[cfg(not(feature = "fixture"))]
    fn read() -> Result<Self> {
        if std::env::args_os().nth(1).is_some() {
            bail!("不支持的媒体进程启动参数。");
        }
        Ok(Self {})
    }

    #[cfg(feature = "fixture")]
    fn read() -> Result<Self> {
        let mut options = Self {
            fixture: None,
            fixture_range: None,
            fixture_delay: 220,
            fixture_stall: false,
            fixture_trace: false,
        };
        let mut args = std::env::args_os().skip(1);
        while let Some(arg) = args.next() {
            match arg.to_str() {
                Some("--fixture") => {
                    options.fixture = Some(args.next().context("缺少离线样片目录。")?.into())
                }
                Some("--fixture-range") => {
                    let address = args
                        .next()
                        .and_then(|address| address.into_string().ok())
                        .context("缺少离线范围源地址。")?;
                    options.fixture_range = Some(fixture::RangeFixture::parse(address)?);
                }
                Some("--fixture-delay-ms") => {
                    options.fixture_delay = args
                        .next()
                        .and_then(|arg| arg.to_str()?.parse().ok())
                        .context("离线样片延迟必须为毫秒数。")?;
                    ensure!(options.fixture_delay <= 5000, "离线样片延迟超过 5 秒。");
                }
                Some("--fixture-stall-old") => options.fixture_stall = true,
                Some("--fixture-trace") => options.fixture_trace = true,
                _ => bail!("不支持的媒体进程启动参数。"),
            }
        }
        Ok(options)
    }
}

fn spawn_input() -> mpsc::Receiver<Result<Vec<u8>>> {
    // A full policy with 128 domain patterns can exceed 33 KiB before the media URL.
    const LINE_LIMIT: u64 = 64 * 1024;
    let (tx, rx) = mpsc::channel(32);
    std::thread::spawn(move || {
        let stdin = std::io::stdin();
        let mut input = stdin.lock();
        loop {
            let mut line = Vec::new();
            let mut limited = std::io::Read::take(&mut input, LINE_LIMIT + 1);
            let result = match limited.read_until(b'\n', &mut line) {
                Ok(0) => return,
                Ok(size) if size as u64 > LINE_LIMIT => Err(anyhow!("请求行超过 64 KiB。")),
                Ok(_) => Ok(line),
                Err(error) => Err(error.into()),
            };
            let invalid = result.is_err();
            if tx.blocking_send(result).is_err() || invalid {
                return;
            }
        }
    });
    rx
}

fn spawn_output() -> (mpsc::UnboundedSender<Value>, oneshot::Receiver<Result<()>>) {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let (finished, result) = oneshot::channel();
    std::thread::spawn(move || {
        let result = (|| -> Result<()> {
            let stdout = std::io::stdout();
            let mut output = stdout.lock();
            while let Some(value) = rx.blocking_recv() {
                serde_json::to_writer(&mut output, &value)?;
                output.write_all(b"\n")?;
                output.flush()?;
            }
            Ok(())
        })();
        let _ = finished.send(result);
    });
    (tx, result)
}

#[tokio::main]
pub async fn run_cli() -> Result<()> {
    let settings = Settings::read()?;
    let origin = Arc::new(net::Origin::new(&settings)?);
    let (output, mut writer) = spawn_output();
    let service = Arc::new(Service {
        file_probe: probe::FileProbe::new(origin.clone()),
        #[cfg(feature = "fixture")]
        file: Arc::new(file::Files::new(origin.clone())),
        hls: Arc::new(hls::Hls::new(origin, output.clone())),
        relays: Default::default(),
        output: output.clone(),
    });
    let mut input = spawn_input();
    let mut pending = HashMap::<i64, CancellationToken>::new();
    let mut jobs = JoinSet::new();
    let mut output_finished = None;
    loop {
        tokio::select! {
            result = &mut writer => { output_finished = Some(result); break; }
            Some(done) = jobs.join_next(), if !jobs.is_empty() => {
                let id = done.context("媒体请求工作线程异常结束。")?;
                pending.remove(&id);
            }
            line = input.recv() => {
                let Some(line) = line else { break; };
                let value: Value = match line.and_then(|line| Ok(serde_json::from_slice(&line)?)) {
                    Ok(value) => value,
                    Err(_) => { if !respond(&output, failed(0, Failure::new("bad-request", "请求不是有效的 UTF-8 JSON。"))) { break; } continue; }
                };
                let id = value.get("id").and_then(Value::as_i64).unwrap_or(0);
                if value.get("op").and_then(Value::as_str) == Some("networkChanged")
                    && value.as_object().is_none_or(|fields| {
                        fields.keys().any(|key| key != "id" && key != "op")
                    })
                {
                    if !respond(&output, failed(id, Failure::new("bad-request", "网络切换通知不接受额外参数。"))) { break; }
                    continue;
                }
                let Ok(Request { id, operation }) = serde_json::from_value(value) else {
                    if !respond(&output, failed(id, Failure::new("bad-request", "请求字段无效或不支持该操作。"))) { break; }
                    continue;
                };
                match operation {
                    Operation::Shutdown => { respond(&output, json!({"id": id, "result": {}})); break; }
                    Operation::Cancel { request } => {
                        if let Some(token) = pending.get(&request) { token.cancel(); }
                        if !respond(&output, json!({"id": id, "result": {}})) { break; }
                    }
                    operation @ (Operation::Seek { .. } | Operation::Buffer { .. } | Operation::Close { .. } | Operation::NetworkChanged) => {
                        if matches!(operation, Operation::NetworkChanged) && pending.contains_key(&id) {
                            if !respond(&output, failed(id, Failure::new("busy", "请求 ID 重复。"))) { break; }
                            continue;
                        }
                        let result = service.clone().run(operation, CancellationToken::new()).await;
                        let message = match result {
                            Ok(data) => json!({"id": id, "result": data}),
                            Err(error) => failed(id, Failure::classify(error)),
                        };
                        if !respond(&output, message) { break; }
                    }
                    operation => {
                        if pending.contains_key(&id) || pending.len() >= 64 {
                            if !respond(&output, failed(id, Failure::new("busy", "请求 ID 重复或待处理请求过多。"))) { break; }
                            continue;
                        }
                        let token = CancellationToken::new();
                        pending.insert(id, token.clone());
                        let service = service.clone();
                        jobs.spawn(async move {
                            let future = service.clone().run(operation, token.clone());
                            let result = tokio::select! {
                                biased;
                                _ = token.cancelled() => Err(Failure::new("cancelled", "请求已取消。")),
                                data = future => data.map_err(Failure::classify),
                            };
                            let message = match result {
                                Ok(data) => json!({"id": id, "result": data}),
                                Err(failure) => failed(id, failure),
                            };
                            respond(&service.output, message);
                            id
                        });
                    }
                }
            }
        }
    }
    for token in pending.values() {
        token.cancel();
    }
    while jobs.join_next().await.is_some() {}
    for (_, relay) in service.relays.lock().await.drain() {
        relay.close();
    }
    drop(service);
    drop(output);
    // Relay tasks release their writers after the lifetime is cancelled.
    let result = if let Some(result) = output_finished {
        result
    } else {
        tokio::time::timeout(Duration::from_secs(3), writer)
            .await
            .context("媒体进程关闭超时。")?
    };
    result.context("输出线程异常结束。")??;
    Ok(())
}
