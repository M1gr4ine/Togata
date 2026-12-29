use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, StatusCode, header};
use serde_json::json;
use tokio::fs::File;
use tokio::io::{AsyncReadExt, AsyncSeekExt, SeekFrom};
use url::Url;

use crate::net::{Body, Incoming};

pub const HOST: &str = "fixture.example";

#[derive(Clone)]
pub struct RangeFixture {
    pub address: String,
    pub url: Url,
}

impl RangeFixture {
    pub fn parse(address: String) -> Result<Self> {
        let message = "离线范围源必须是 http://127.0.0.1:<端口>/range.mp4。";
        let port = address
            .strip_prefix("http://127.0.0.1:")
            .and_then(|tail| tail.strip_suffix("/range.mp4"))
            .filter(|port| !port.starts_with('0') && port.bytes().all(|byte| byte.is_ascii_digit()))
            .and_then(|port| port.parse::<u16>().ok())
            .context(message)?;
        ensure!(port != 0, message);
        let url = Url::parse(&address).context(message)?;
        Ok(Self { address, url })
    }
}

pub struct Fixture {
    root: PathBuf,
    delay: u64,
    stall: bool,
    trace: bool,
    clock: Instant,
}

impl Fixture {
    pub fn new(root: &Path, delay: u64, stall: bool, trace: bool) -> Result<Self> {
        let root = root.canonicalize().context("无法打开离线样片目录。")?;
        ensure!(root.is_dir(), "离线样片目录无效。");
        Ok(Self {
            root,
            delay,
            stall,
            trace,
            clock: Instant::now(),
        })
    }

    pub async fn get(
        &self,
        url: &Url,
        range: Option<(u64, Option<u64>)>,
        validator: Option<&str>,
    ) -> Result<Incoming> {
        ensure!(
            url.host_str() == Some(HOST),
            "离线模式只允许读取 fixture.example 的指定样片目录。"
        );
        let mut path = self.root.clone();
        for encoded in url.path_segments().context("离线样片链接没有路径。")? {
            let segment = percent_encoding::percent_decode_str(encoded)
                .decode_utf8()
                .context("离线样片路径无效。")?;
            ensure!(
                !segment.is_empty()
                    && !matches!(segment.as_ref(), "." | "..")
                    && !segment.contains(['/', '\\', ':'])
                    && !segment.ends_with(['.', ' ']),
                "离线样片路径无效。"
            );
            path.push(segment.as_ref());
        }
        let path = tokio::fs::canonicalize(path)
            .await
            .context("离线样片不存在。")?;
        ensure!(path.starts_with(&self.root), "离线样片路径在指定目录之外。");
        let name = path
            .file_stem()
            .and_then(|name| name.to_str())
            .unwrap_or("");
        let extension = path
            .extension()
            .and_then(|extension| extension.to_str())
            .unwrap_or("");
        let mime = match extension {
            "ts" => "video/mp2t",
            "m3u8" => "application/vnd.apple.mpegurl",
            "mp4" => "video/mp4",
            "webm" => "video/webm",
            "vtt" => "text/vtt",
            _ => return Err(anyhow::anyhow!("不支持的离线样片格式。")),
        };
        let mut input = File::open(&path).await.context("无法读取离线样片。")?;
        let stat = input.metadata().await?;
        ensure!(
            stat.is_file() && stat.len() > 0,
            "离线样片不是有效的非空文件。"
        );
        let length = stat.len();
        let is_progressive = matches!(extension, "mp4" | "webm");
        let split = (extension == "ts")
            .then(|| {
                url.query_pairs().find_map(|(key, value)| {
                    (key == "split")
                        .then(|| value.parse::<u64>().ok())
                        .flatten()
                })
            })
            .flatten()
            .filter(|&size| size > 0);
        let changed = url
            .query_pairs()
            .any(|(key, value)| key == "change" && value == "1");
        let block = if is_progressive {
            256 * 1024
        } else {
            64 * 1024
        };
        let trace = if is_progressive {
            Some(("range", range.map_or(0, |range| range.0)))
        } else if extension == "ts"
            && (range.is_none() || range.is_some_and(|(offset, _)| offset != 0))
        {
            Some(("segment", name.parse().unwrap_or(0)))
        } else {
            None
        };
        let mut trace = self
            .trace
            .then_some(trace)
            .flatten()
            .map(|(kind, target)| Trace {
                kind,
                target,
                name: name.to_owned(),
                clock: self.clock,
                complete: false,
            });
        if let Some(trace) = &trace {
            trace.emit("start");
        }
        if is_progressive {
            let offset = range.map_or(0, |range| range.0);
            if self.stall && (120_000_001..130_000_000).contains(&offset) {
                tokio::time::sleep(Duration::from_millis(1600)).await;
            } else if self.delay != 0 {
                tokio::time::sleep(Duration::from_millis(135)).await;
            }
        } else if extension == "ts" && range.is_none() {
            let delay = if self.stall && matches!(name, "19" | "22") {
                1600
            } else {
                self.delay
            };
            if delay != 0 {
                tokio::time::sleep(Duration::from_millis(delay)).await;
            }
        }
        if let Some(trace) = &trace {
            trace.emit("ready");
        }
        let version = if changed && range.is_some_and(|range| range.0 != 0) {
            "\"fixture-2\""
        } else {
            "\"fixture-1\""
        };
        let selected = if (is_progressive || split.is_some())
            && (validator.is_none_or(|v| v == version) || changed)
        {
            Some(range.unwrap_or((0, None)))
        } else {
            None
        };
        let mut headers = HeaderMap::new();
        headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(mime));
        let (status, first, last) = if let Some((from, to)) = selected {
            ensure!(from < length, "请求的离线样片范围超限。");
            let highest = split.map_or(length - 1, |size| {
                from.saturating_add(size - 1).min(length - 1)
            });
            let limit = to.unwrap_or(highest).min(highest);
            ensure!(limit >= from, "请求的离线样片范围无效。");
            headers.insert(
                header::CONTENT_RANGE,
                format!("bytes {from}-{limit}/{length}").parse()?,
            );
            headers.insert(header::ETAG, version.parse()?);
            (StatusCode::PARTIAL_CONTENT, from, limit)
        } else {
            (StatusCode::OK, 0, length - 1)
        };
        let remaining = last - first + 1;
        headers.insert(header::CONTENT_LENGTH, remaining.to_string().parse()?);
        if first != 0 {
            input.seek(SeekFrom::Start(first)).await?;
        }
        let delay = if is_progressive && self.delay != 0 {
            Duration::from_millis(if name == "handoff" { 45 } else { 8 })
        } else {
            Duration::ZERO
        };
        Ok(Incoming {
            url: url.clone(),
            status,
            headers,
            transfer: None,
            body: Body::Fixture(FixtureBody {
                input,
                remaining,
                block,
                delay,
                first: true,
                trace: trace.take(),
            }),
        })
    }
}

struct Trace {
    kind: &'static str,
    target: u64,
    name: String,
    clock: Instant,
    complete: bool,
}

impl Trace {
    fn emit(&self, phase: &str) {
        eprintln!(
            "{}",
            json!({"fixture": self.kind, "phase": phase, "target": self.target, "name": self.name, "ms": self.clock.elapsed().as_secs_f64() * 1000.0})
        );
    }
}

impl Drop for Trace {
    fn drop(&mut self) {
        if !self.complete {
            self.emit("abort");
        }
    }
}

pub struct FixtureBody {
    input: File,
    remaining: u64,
    block: usize,
    delay: Duration,
    first: bool,
    trace: Option<Trace>,
}

impl FixtureBody {
    pub async fn next(&mut self) -> Result<Option<Bytes>> {
        if self.remaining == 0 {
            return Ok(None);
        }
        if !self.first && !self.delay.is_zero() {
            tokio::time::sleep(self.delay).await;
        }
        if self.first
            && let Some(trace) = &self.trace
        {
            trace.emit("block");
        }
        self.first = false;
        let mut data = vec![0; self.remaining.min(self.block as u64) as usize];
        self.input
            .read_exact(&mut data)
            .await
            .context("离线样片不完整。")?;
        self.remaining -= data.len() as u64;
        if self.remaining == 0
            && let Some(trace) = &mut self.trace
        {
            trace.complete = true;
            trace.emit("done");
        }
        Ok(Some(Bytes::from(data)))
    }
}

#[cfg(test)]
mod range_tests {
    use super::*;

    #[test]
    fn range_fixture_requires_an_exact_ipv4_loopback_origin() {
        for address in [
            "http://127.0.0.1/range.mp4",
            "http://127.0.0.1:0/range.mp4",
            "http://127.0.0.1:65536/range.mp4",
            "http://127.0.0.1:1234/range.mp4?test=1",
            "http://127.0.0.1:1234/range.mp4#clip",
            "http://127.0.0.1:1234/x/../range.mp4",
            "http://127.0.0.1:1234/%72ange.mp4",
            "http://localhost:1234/range.mp4",
            "http://127.1:1234/range.mp4",
            "http://127.0.0.2:1234/range.mp4",
            "http://[::1]:1234/range.mp4",
            "http://127.0.0.1:1234@127.0.0.2/range.mp4",
            "https://127.0.0.1:1234/range.mp4",
            " http://127.0.0.1:1234/range.mp4",
        ] {
            assert!(
                RangeFixture::parse(address.to_owned()).is_err(),
                "{address}"
            );
        }
        for port in [1, 80, 13542, 65535] {
            let address = format!("http://127.0.0.1:{port}/range.mp4");
            let fixture = RangeFixture::parse(address.clone()).unwrap();
            assert_eq!(fixture.address, address);
            assert_eq!(fixture.url.port_or_known_default(), Some(port));
        }
    }
}
