#[cfg(feature = "fixture")]
use std::future::Future;
use std::net::SocketAddr;
#[cfg(feature = "fixture")]
use std::pin::Pin;
#[cfg(feature = "fixture")]
use std::sync::atomic::AtomicU64;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[cfg(feature = "fixture")]
use anyhow::ensure;
use anyhow::{Context, Result, anyhow};
use bytes::Bytes;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, tcp::OwnedReadHalf, tcp::OwnedWriteHalf};
use tokio::sync::{Semaphore, mpsc};
use tokio_util::sync::CancellationToken;

use crate::cache::Ticket;
use crate::net::PlaybackBuffer;
use crate::{Failure, Info, hls};
#[cfg(feature = "fixture")]
use crate::{file, net};

pub enum Media {
    Hls(Arc<hls::Hls>, Arc<hls::Asset>),
    #[cfg(feature = "fixture")]
    File(Arc<file::Files>, file::Selection),
}

#[derive(Clone)]
struct Waiter {
    serial: u64,
    index: usize,
    epoch: u64,
    cancel: CancellationToken,
}

struct Prefetch {
    index: usize,
    cancel: CancellationToken,
    seek: bool,
}

#[derive(Default)]
struct Flow {
    serial: u64,
    epoch: u64,
    latest: Option<Waiter>,
    prefetch: Option<Prefetch>,
    hint: Option<usize>,
    initial_second: Option<CancellationToken>,
    buffer: Option<PlaybackBuffer>,
}

pub struct Relay {
    media: Media,
    token: String,
    address: SocketAddr,
    listener: Mutex<Option<TcpListener>>,
    output: mpsc::UnboundedSender<Value>,
    stop: CancellationToken,
    slots: Semaphore,
    caption: Semaphore,
    faulted: AtomicBool,
    #[cfg(feature = "fixture")]
    file_serial: AtomicU64,
    flow: Mutex<Flow>,
}

pub fn bind() -> Result<(TcpListener, SocketAddr, String)> {
    let listener = std::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))
        .context("无法启动本机播放中继。")?;
    listener.set_nonblocking(true)?;
    let address = listener
        .local_addr()
        .context("无法取得本机播放中继端口。")?;
    let mut secret = [0; 24];
    getrandom::fill(&mut secret).map_err(|_| anyhow!("无法生成安全的播放地址。"))?;
    let token = secret.iter().map(|byte| format!("{byte:02x}")).collect();
    Ok((TcpListener::from_std(listener)?, address, token))
}

impl Relay {
    pub async fn open(media: Media, output: mpsc::UnboundedSender<Value>) -> Result<Arc<Self>> {
        let (listener, address, token) = bind()?;
        let limit = match &media {
            Media::Hls(..) => 5,
            #[cfg(feature = "fixture")]
            Media::File(..) => 4,
        };
        Ok(Arc::new(Self {
            media,
            token,
            address,
            listener: Mutex::new(Some(listener)),
            output,
            stop: CancellationToken::new(),
            slots: Semaphore::new(limit),
            caption: Semaphore::new(1),
            faulted: AtomicBool::new(false),
            #[cfg(feature = "fixture")]
            file_serial: AtomicU64::new(0),
            flow: Mutex::new(Flow::default()),
        }))
    }

    pub fn handle(&self) -> &str {
        &self.token
    }

    pub fn url(&self) -> String {
        let last = match &self.media {
            Media::Hls(..) => "index.m3u8",
            #[cfg(feature = "fixture")]
            Media::File(_, file) if file.head.mime == "video/webm" => "movie.webm",
            #[cfg(feature = "fixture")]
            Media::File(..) => "movie.mp4",
        };
        format!("http://{}/{}/{last}", self.address, self.token)
    }

    pub fn decorate(&self, info: &mut Info) {
        for (index, subtitle) in info.subtitles.iter_mut().enumerate() {
            subtitle.url = format!("http://{}/{}/{index}.vtt", self.address, self.token);
        }
    }

    pub fn start(self: &Arc<Self>) {
        let listener = self
            .listener
            .lock()
            .unwrap()
            .take()
            .expect("new relay has one listener");
        match &self.media {
            Media::Hls(engine, asset) => {
                if let Ok(first) = engine.segment(asset.clone(), 0, None) {
                    self.prefetch(first, 0, None, None);
                }
                if let Some(second) = engine.join(asset, 1) {
                    let token = self.stop.child_token();
                    self.flow.lock().unwrap().initial_second = Some(token.clone());
                    tokio::spawn(async move {
                        tokio::select! { _ = token.cancelled() => {}, _ = second.get() => {} }
                    });
                }
            }
            #[cfg(feature = "fixture")]
            Media::File(..) => {
                let relay = self.clone();
                tokio::spawn(async move {
                    let Media::File(_, selected) = &relay.media else {
                        unreachable!()
                    };
                    tokio::select! { _ = relay.stop.cancelled() => {}, _ = selected.warm() => {} }
                });
            }
        }
        let relay = self.clone();
        tokio::spawn(async move {
            relay.listen(listener).await;
        });
    }

    pub fn close(&self) {
        self.stop.cancel();
    }

    pub fn buffer(&self, seconds: f64, speed: f64) -> Result<()> {
        let mut flow = self.flow.lock().unwrap();
        let sample = PlaybackBuffer::update(flow.buffer, seconds, speed)?;
        if matches!(&self.media, Media::Hls(_, asset) if asset.automatic()) {
            flow.buffer = Some(sample);
        }
        Ok(())
    }

    pub fn network_changed(&self) {
        let mut flow = self.flow.lock().unwrap();
        flow.buffer = None;
        if let Some(old) = flow.prefetch.take() {
            old.cancel.cancel();
        }
        if let Some(start) = flow.initial_second.take() {
            start.cancel();
        }
    }

    pub fn seek(self: &Arc<Self>, seconds: f64, cached: bool) {
        let (engine, asset) = match &self.media {
            Media::Hls(engine, asset) => (engine, asset),
            #[cfg(feature = "fixture")]
            Media::File(..) => {
                self.file_serial.fetch_add(1, Ordering::Relaxed);
                return;
            }
        };
        self.flow.lock().unwrap().buffer = None;
        if cached || seconds >= asset.list.seconds {
            let mut flow = self.flow.lock().unwrap();
            if flow.prefetch.as_ref().is_some_and(|fetch| fetch.seek)
                && let Some(fetch) = flow.prefetch.take()
            {
                fetch.cancel.cancel();
            }
            flow.hint = None;
            let epoch = flow.epoch;
            if let Some(current) = &mut flow.latest {
                current.epoch = epoch;
            }
            return;
        }
        let index = asset.list.segment_at(seconds);
        let Ok(ticket) = engine.segment(asset.clone(), index, None) else {
            return;
        };
        let epoch = {
            let mut flow = self.flow.lock().unwrap();
            if flow.hint == Some(index) {
                return;
            }
            flow.epoch += 1;
            flow.hint = Some(index);
            flow.epoch
        };
        self.prefetch(ticket, index, Some(epoch), None);
    }

    fn prefetch(
        self: &Arc<Self>,
        ticket: Ticket<Bytes>,
        index: usize,
        seek_epoch: Option<u64>,
        after_get: Option<u64>,
    ) {
        let cancel = self.stop.child_token();
        {
            let mut flow = self.flow.lock().unwrap();
            if seek_epoch.is_some_and(|epoch| epoch != flow.epoch)
                || after_get.is_some_and(|serial| {
                    flow.latest.as_ref().is_none_or(|current| {
                        current.serial != serial || current.epoch != flow.epoch
                    })
                })
            {
                return;
            }
            if seek_epoch.is_none() && flow.prefetch.as_ref().is_some_and(|old| old.index == index)
            {
                return;
            }
            if index != 0
                && let Some(start) = flow.initial_second.take()
            {
                start.cancel();
            }
            if let Some(old) = flow.prefetch.replace(Prefetch {
                index,
                cancel: cancel.clone(),
                seek: seek_epoch.is_some(),
            }) {
                old.cancel.cancel();
            }
        }
        let relay = self.clone();
        tokio::spawn(async move {
            let loaded = tokio::select! { _ = cancel.cancelled() => return, result = ticket.get() => result };
            let mut flow = relay.flow.lock().unwrap();
            if cancel.is_cancelled() {
                return;
            }
            flow.prefetch = None;
            if seek_epoch == Some(flow.epoch) {
                flow.hint = None;
                if loaded.is_ok()
                    && let Some(old) = &flow.latest
                    && old.epoch != flow.epoch
                    && old.index.abs_diff(index) > 1
                {
                    old.cancel.cancel();
                }
            }
        });
    }

    fn begin_get(&self, index: usize) -> (Waiter, Option<Waiter>) {
        let mut flow = self.flow.lock().unwrap();
        flow.serial += 1;
        let stale = flow.hint.is_some_and(|target| target.abs_diff(index) > 1);
        let current = Waiter {
            serial: flow.serial,
            index,
            epoch: if stale { flow.epoch - 1 } else { flow.epoch },
            cancel: self.stop.child_token(),
        };
        let prior = flow.latest.replace(current.clone());
        if !stale {
            flow.hint = None;
        }
        if flow.prefetch.as_ref().is_some_and(|ready| {
            ready.index != index && ready.index != index + 1 && flow.hint != Some(ready.index)
        }) {
            flow.prefetch.take().unwrap().cancel.cancel();
        }
        (current, prior)
    }

    fn latest(&self, current: &Waiter) -> bool {
        let flow = self.flow.lock().unwrap();
        flow.latest
            .as_ref()
            .is_some_and(|latest| latest.epoch == flow.epoch && latest.serial == current.serial)
    }

    fn fault(&self, error: Failure) {
        if self.stop.is_cancelled() || self.faulted.swap(true, Ordering::AcqRel) {
            return;
        }
        match &self.media {
            Media::Hls(engine, asset) => engine.invalidate(asset),
            #[cfg(feature = "fixture")]
            Media::File(engine, selected) => engine.invalidate(selected, error.clone()),
        }
        let _ = self.output.send(json!({"event": "fault", "stream": self.token, "code": error.code, "error": error.message.as_ref()}));
    }

    async fn listen(self: Arc<Self>, listener: TcpListener) {
        loop {
            let accept = tokio::select! { _ = self.stop.cancelled() => break, accepted = listener.accept() => accepted };
            let Ok((stream, _)) = accept else {
                self.fault(Failure::new("failed", "本机播放中继连接异常。"));
                break;
            };
            let relay = self.clone();
            tokio::spawn(async move {
                let Ok(permit) = relay.slots.try_acquire() else {
                    return;
                };
                let _permit = permit;
                if stream.set_nodelay(true).is_err() {
                    return;
                }
                let (mut read, mut write) = stream.into_split();
                let request = tokio::select! {
                    _ = relay.stop.cancelled() => return,
                    request = tokio::time::timeout(Duration::from_secs(3), request(&mut read, relay.address)) => request,
                };
                let request = match request {
                    Ok(Ok(request)) => request,
                    Ok(Err(status)) => {
                        let _ = reply::empty(&mut write, status).await;
                        return;
                    }
                    Err(_) => return,
                };
                // A cancelled mpv request closes the input side. Do not wait for
                // an upstream timeout before releasing its ownership of the fetch.
                let mut unexpected = [0];
                tokio::select! {
                    biased;
                    _ = relay.stop.cancelled() => {},
                    _ = read.read(&mut unexpected) => {},
                    _ = relay.serve(request, &mut write) => {},
                }
            });
        }
    }

    async fn serve(self: &Arc<Self>, request: Request, write: &mut OwnedWriteHalf) -> Result<()> {
        let Some(path) = request
            .path
            .strip_prefix('/')
            .and_then(|path| path.strip_prefix(&self.token))
            .and_then(|path| path.strip_prefix('/'))
        else {
            return reply::empty(write, "404 Not Found").await;
        };
        match &self.media {
            Media::Hls(engine, asset) => {
                if path == "index.m3u8" {
                    return reply::full(
                        write,
                        "application/vnd.apple.mpegurl",
                        &asset.list.render(),
                        &request,
                    )
                    .await;
                }
                if let Some(index) = numbered(path, ".vtt", asset.captions.len()) {
                    let read = async {
                        let _permit = self.caption.acquire().await.context("字幕通道已经关闭。")?;
                        engine.caption(asset.clone(), index).await
                    };
                    let Ok(Ok(caption)) = tokio::time::timeout(Duration::from_secs(20), read).await
                    else {
                        return reply::empty(write, "502 Bad Gateway").await;
                    };
                    return reply::full(write, "text/vtt; charset=utf-8", &caption, &request).await;
                }
                let Some(index) = numbered(path, ".ts", asset.list.parts.len()) else {
                    return reply::empty(write, "404 Not Found").await;
                };
                if request.head {
                    let Ok(ticket) = engine.segment(asset.clone(), index, None) else {
                        return reply::empty(write, "503 Service Unavailable").await;
                    };
                    let loaded = ticket.get().await;
                    return match loaded {
                        Ok(segment) => reply::full(write, "video/mp2t", &segment, &request).await,
                        Err(_) => reply::empty(write, "502 Bad Gateway").await,
                    };
                }
                let (current, old) = self.begin_get(index);
                let buffer = self.flow.lock().unwrap().buffer;
                let ticket = match engine.segment(asset.clone(), index, buffer) {
                    Ok(ticket) => ticket,
                    Err(error) => {
                        if self.latest(&current) {
                            self.fault(Failure::classify(error));
                        }
                        return reply::empty(write, "503 Service Unavailable").await;
                    }
                };
                let received = tokio::select! {
                    _ = current.cancel.cancelled() => return Ok(()),
                    result = ticket.get() => result,
                };
                let segment = match received {
                    Ok(segment) => segment,
                    Err(error) => {
                        if self.latest(&current) {
                            self.fault(Failure::classify(error));
                        }
                        return reply::empty(write, "502 Bad Gateway").await;
                    }
                };
                if self.latest(&current) {
                    if let Some(old) = old
                        && old.index.abs_diff(index) > 1
                    {
                        old.cancel.cancel();
                    }
                    let buffer = self.flow.lock().unwrap().buffer;
                    if index + 1 < asset.list.parts.len()
                        && buffer.is_none_or(PlaybackBuffer::prefetch)
                        && let Ok(next) = engine.segment(asset.clone(), index + 1, buffer)
                    {
                        self.prefetch(next, index + 1, None, Some(current.serial));
                    }
                }
                reply::full(write, "video/mp2t", &segment, &request).await
            }
            #[cfg(feature = "fixture")]
            Media::File(engine, selected) => {
                let name = if selected.head.mime == "video/webm" {
                    "movie.webm"
                } else {
                    "movie.mp4"
                };
                if path != name {
                    return reply::empty(write, "404 Not Found").await;
                }
                let total = selected.head.total;
                let Some((mut cursor, end)) = request.bounds(total) else {
                    return reply::unsatisfied(write, total).await;
                };
                let serial = if request.head {
                    0
                } else {
                    self.file_serial.fetch_add(1, Ordering::Relaxed) + 1
                };
                reply::headers(
                    write,
                    selected.head.mime,
                    total,
                    request.range.is_some(),
                    cursor,
                    end,
                )
                .await?;
                if request.head {
                    return Ok(());
                }
                let result = self
                    .file_body(engine, selected, write, &mut cursor, end)
                    .await;
                if let Err(error) = result
                    && self.file_serial.load(Ordering::Relaxed) == serial
                    && error.downcast_ref::<std::io::Error>().is_none()
                {
                    self.fault(Failure::classify(error));
                }
                Ok(())
            }
        }
    }

    #[cfg(feature = "fixture")]
    async fn file_body(
        &self,
        engine: &file::Files,
        selected: &file::Selection,
        out: &mut OwnedWriteHalf,
        cursor: &mut u64,
        end: u64,
    ) -> Result<()> {
        let tail = selected.head.prefix;
        // mpv starts an open-ended range for every random seek. Let the
        // first window drain before speculating beyond a new landing point.
        // Explicit finite reads and normal playback still pipeline from byte 0.
        let initial = *cursor;
        let random_seek = initial > tail && end + 1 == selected.head.total;
        let mut ahead =
            (*cursor < tail && tail <= end && selected.replay(tail).0.is_none()).then(|| {
                Ahead::new(
                    engine,
                    selected,
                    tail,
                    remote_end(tail, end, selected.replay(tail).1),
                )
            });
        while *cursor <= end && *cursor < tail {
            let at = *cursor;
            let copy = async {
                let block = selected.cached(at).await?;
                let length = (block.len() as u64).min(end - at + 1) as usize;
                out.write_all(&block[..length]).await?;
                Ok::<_, anyhow::Error>(length)
            };
            let length = alongside(&mut ahead, copy).await?;
            *cursor += length as u64;
        }
        while *cursor <= end {
            selected.check_version()?;
            let (cached, next_cached) = selected.replay(*cursor);
            if let Some(cached) = cached {
                let length = cached.len().min((end - *cursor + 1) as usize);
                alongside(&mut ahead, out.write_all(&cached[..length])).await?;
                *cursor += length as u64;
                continue;
            }
            let from = *cursor;
            let last = remote_end(from, end, next_cached);
            let mut incoming = if let Some(fetch) = ahead
                .take()
                .filter(|fetch| fetch.from == from && fetch.to == last)
            {
                fetch.finish().await?
            } else {
                engine.range(selected, from, last).await?
            };
            while let Some(bytes) = alongside(&mut ahead, incoming.next()).await? {
                ensure!(
                    bytes.len() as u64 <= last + 1 - *cursor,
                    "文件续传超出申报范围。"
                );
                selected.save_replay(*cursor, &bytes);
                *cursor += bytes.len() as u64;
                if ahead.is_none()
                    && last < end
                    && (!random_seek || from != initial)
                    && *cursor - from >= file::WINDOW / 2
                {
                    let next = last + 1;
                    if let (None, boundary) = selected.replay(next) {
                        ahead = Some(Ahead::new(
                            engine,
                            selected,
                            next,
                            remote_end(next, end, boundary),
                        ));
                    }
                }
                alongside(&mut ahead, out.write_all(&bytes)).await?;
            }
            ensure!(*cursor == last + 1, "文件续传未完整返回申报范围。");
        }
        Ok(())
    }
}

#[cfg(feature = "fixture")]
fn remote_end(from: u64, end: u64, next_cached: Option<u64>) -> u64 {
    from.saturating_add(file::WINDOW - 1)
        .min(end)
        .min(next_cached.map_or(end, |next| next - 1))
}

#[cfg(feature = "fixture")]
type Fetch<'a> = Pin<Box<dyn Future<Output = Result<net::Incoming>> + Send + 'a>>;

#[cfg(feature = "fixture")]
struct Ahead<'a> {
    from: u64,
    to: u64,
    state: Result<Fetch<'a>, Result<net::Incoming>>,
}

#[cfg(feature = "fixture")]
impl<'a> Ahead<'a> {
    fn new(engine: &'a file::Files, file: &'a file::Selection, from: u64, to: u64) -> Self {
        Self {
            from,
            to,
            state: Ok(Box::pin(engine.range(file, from, to))),
        }
    }

    async fn finish(self) -> Result<net::Incoming> {
        match self.state {
            Ok(pending) => pending.await,
            Err(ready) => ready,
        }
    }
}

// A continuation is owned by this socket. FIN/RST drops the pending future
// or buffered response without detaching speculative upstream reads.
#[cfg(feature = "fixture")]
async fn alongside<T>(ahead: &mut Option<Ahead<'_>>, work: impl Future<Output = T>) -> T {
    if let Some(ahead) = ahead
        && let Ok(pending) = &mut ahead.state
    {
        tokio::pin!(work);
        tokio::select! {
            biased;
            ready = pending => { ahead.state = Err(ready); work.await }
            finished = &mut work => finished,
        }
    } else {
        work.await
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        self.stop.cancel();
    }
}

fn numbered(path: &str, suffix: &str, count: usize) -> Option<usize> {
    let number = path.strip_suffix(suffix)?;
    let parsed = number.parse::<usize>().ok()?;
    (parsed < count && parsed.to_string() == number).then_some(parsed)
}

pub struct Request {
    pub head: bool,
    pub path: String,
    pub range: Option<String>,
}

impl Request {
    pub(crate) fn bounds(&self, size: u64) -> Option<(u64, u64)> {
        if size == 0 {
            return None;
        }
        let Some(range) = &self.range else {
            return Some((0, size - 1));
        };
        let (begin, end) = range.strip_prefix("bytes=")?.split_once('-')?;
        let decimal = |raw: &str| {
            raw.bytes()
                .all(|byte| byte.is_ascii_digit())
                .then(|| raw.parse::<u64>().ok())
                .flatten()
        };
        if begin.is_empty() {
            let length = decimal(end)?;
            return (length > 0).then_some((size.saturating_sub(length), size - 1));
        }
        let begin = decimal(begin)?;
        let end = if end.is_empty() {
            size - 1
        } else {
            decimal(end)?.min(size - 1)
        };
        (begin <= end).then_some((begin, end))
    }
}

pub async fn request(
    read: &mut OwnedReadHalf,
    address: SocketAddr,
) -> std::result::Result<Request, &'static str> {
    let bad = "400 Bad Request";
    let mut bytes = [0; 8192];
    let mut used = 0;
    let stop = loop {
        if used == bytes.len() {
            return Err("431 Request Header Fields Too Large");
        }
        let length = read.read(&mut bytes[used..]).await.map_err(|_| bad)?;
        if length == 0 {
            return Err(bad);
        }
        let before = used.saturating_sub(3);
        used += length;
        if let Some(end) = bytes[before..used]
            .windows(4)
            .position(|bytes| bytes == b"\r\n\r\n")
        {
            break before + end + 4;
        }
    };
    if stop != used {
        return Err(bad);
    }
    let mut headers = [httparse::EMPTY_HEADER; 48];
    let mut parsed = httparse::Request::new(&mut headers);
    let result = parsed.parse(&bytes[..used]).map_err(|_| bad)?;
    if !result.is_complete() || parsed.version != Some(1) {
        return Err(bad);
    }
    let head = match parsed.method {
        Some("HEAD") => true,
        Some("GET") => false,
        _ => return Err("405 Method Not Allowed"),
    };
    let mut host = None;
    let mut range = None;
    for header in parsed.headers {
        if header.name.eq_ignore_ascii_case("Host") {
            if host.replace(header.value).is_some() {
                return Err(bad);
            }
        } else if header.name.eq_ignore_ascii_case("Range") {
            if range
                .replace(
                    std::str::from_utf8(header.value)
                        .map_err(|_| bad)?
                        .to_owned(),
                )
                .is_some()
            {
                return Err(bad);
            }
        } else if header.name.eq_ignore_ascii_case("Transfer-Encoding")
            || header.name.eq_ignore_ascii_case("Content-Length") && header.value != b"0"
        {
            return Err(bad);
        }
    }
    if host != Some(address.to_string().as_bytes()) {
        return Err("404 Not Found");
    }
    let path = parsed
        .path
        .filter(|path| path.starts_with('/'))
        .ok_or(bad)?
        .to_owned();
    Ok(Request { head, path, range })
}

pub mod reply {
    use super::*;

    pub async fn empty(write: &mut OwnedWriteHalf, status: &str) -> Result<()> {
        let extra = if status.starts_with("405") {
            "Allow: GET, HEAD\r\n"
        } else {
            ""
        };
        write
            .write_all(
                format!(
                    "HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n{extra}\r\n"
                )
                .as_bytes(),
            )
            .await?;
        Ok(())
    }

    pub async fn unsatisfied(write: &mut OwnedWriteHalf, length: u64) -> Result<()> {
        write.write_all(format!("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nContent-Range: bytes */{length}\r\nConnection: close\r\n\r\n").as_bytes()).await?;
        Ok(())
    }

    pub async fn headers(
        write: &mut OwnedWriteHalf,
        mime: &str,
        total: u64,
        partial: bool,
        from: u64,
        to: u64,
    ) -> Result<()> {
        let (status, range) = if partial {
            (
                "206 Partial Content",
                format!("Content-Range: bytes {from}-{to}/{total}\r\n"),
            )
        } else {
            ("200 OK", String::new())
        };
        let length = to - from + 1;
        write.write_all(format!("HTTP/1.1 {status}\r\nContent-Type: {mime}\r\nContent-Length: {length}\r\nAccept-Ranges: bytes\r\n\
            Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n{range}\r\n").as_bytes()).await?;
        Ok(())
    }

    pub async fn full(
        write: &mut OwnedWriteHalf,
        mime: &str,
        bytes: &[u8],
        request: &Request,
    ) -> Result<()> {
        let total = bytes.len() as u64;
        let Some((from, to)) = request.bounds(total) else {
            return unsatisfied(write, total).await;
        };
        headers(write, mime, total, request.range.is_some(), from, to).await?;
        if !request.head {
            write.write_all(&bytes[from as usize..=to as usize]).await?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_single_range_and_suffix() {
        for (raw, expected) in [
            ("bytes=1-3", Some((1, 3))),
            ("bytes=4-", Some((4, 9))),
            ("bytes=-3", Some((7, 9))),
            ("bytes=9-50", Some((9, 9))),
            ("bytes=10-", None),
            ("bytes=-0", None),
            ("bytes=0-2,8-", None),
        ] {
            let request = Request {
                path: String::new(),
                head: false,
                range: Some(raw.to_owned()),
            };
            assert_eq!(request.bounds(10), expected, "{raw}");
        }
    }
}
