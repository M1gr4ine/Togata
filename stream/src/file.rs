use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, ensure};
use bytes::{Buf, Bytes, BytesMut};
use http::{StatusCode, header};
use tokio::sync::watch;
use url::Url;

use crate::cache::{Cache, Ticket};
use crate::net::{self, Incoming, Mode, Origin, Use};
use crate::probe::{assign_tier, webm_info};
use crate::{Failure, Info};

const BLOCK: usize = 256 * 1024;
pub const WINDOW: u64 = 4 * 1024 * 1024;
const REPLAY_LIMIT: usize = 8 * 1024 * 1024;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Container {
    Mp4,
    Webm,
}

impl Container {
    fn mime(self) -> &'static str {
        match self {
            Self::Mp4 => "video/mp4",
            Self::Webm => "video/webm",
        }
    }
}

fn not_applicable(message: &'static str) -> Failure {
    Failure::new("not-applicable", message)
}

#[derive(Clone, Eq, Hash, PartialEq)]
struct Key {
    url: Url,
    mode: Mode,
}

pub struct Files {
    origin: Arc<Origin>,
    current: Mutex<HashMap<Key, Weak<Source>>>,
    ready: Arc<Cache<u64, Arc<Source>>>,
    ids: AtomicU64,
}

#[derive(Clone)]
pub struct Head {
    pub total: u64,
    pub prefix: u64,
    pub mime: &'static str,
    version: String,
}

#[derive(Default)]
struct Progress {
    head: Option<Head>,
    info: Option<Info>,
    blocks: Vec<Bytes>,
    failure: Option<Failure>,
    expires: Option<Instant>,
}

pub struct Source {
    id: u64,
    key: Key,
    container: Container,
    progress: watch::Sender<Progress>,
}

#[derive(Default)]
struct Replay {
    entries: VecDeque<(u64, Bytes)>,
    bytes: usize,
}

pub struct Selection {
    pub head: Head,
    pub source: Arc<Source>,
    work: Option<Ticket<Arc<Source>>>,
    replay: Mutex<Replay>,
}

impl Selection {
    pub fn info(&self) -> Info {
        self.source
            .progress
            .borrow()
            .info
            .clone()
            .unwrap_or_default()
    }

    pub async fn warm(&self) -> Result<()> {
        if let Some(work) = self.work.clone() {
            work.get().await?;
        }
        Ok(())
    }

    pub async fn cached(&self, cursor: u64) -> Result<Bytes> {
        let index = (cursor / BLOCK as u64) as usize;
        let offset = (cursor % BLOCK as u64) as usize;
        let mut sub = self.source.progress.subscribe();
        let ready = sub
            .wait_for(|state| state.failure.is_some() || state.blocks.len() > index)
            .await
            .context("片头缓存已经关闭。")?;
        if let Some(failure) = &ready.failure {
            return Err(failure.clone().into());
        }
        Ok(ready.blocks[index].slice(offset..))
    }

    pub fn replay(&self, cursor: u64) -> (Option<Bytes>, Option<u64>) {
        let replay = self.replay.lock().unwrap();
        let mut next = None;
        for (offset, data) in replay.entries.iter().rev() {
            if cursor >= *offset {
                let at = cursor - offset;
                if at < data.len() as u64 {
                    return (Some(data.slice(at as usize..)), None);
                }
            } else {
                next = Some(next.map_or(*offset, |prior: u64| prior.min(*offset)));
            }
        }
        (None, next)
    }

    pub fn save_replay(&self, offset: u64, data: &Bytes) {
        let mut recent = self.replay.lock().unwrap();
        if self.source.progress.borrow().failure.is_some() {
            return;
        }
        recent.bytes += data.len();
        recent.entries.push_back((offset, data.clone()));
        while recent.bytes > REPLAY_LIMIT || recent.entries.len() > 512 {
            recent.bytes -= recent.entries.pop_front().unwrap().1.len();
        }
    }

    pub fn check_version(&self) -> Result<()> {
        if let Some(error) = &self.source.progress.borrow().failure {
            return Err(error.clone().into());
        }
        Ok(())
    }
}

impl Files {
    pub fn new(origin: Arc<Origin>) -> Self {
        Self {
            origin,
            current: Mutex::new(HashMap::new()),
            ids: AtomicU64::new(1),
            ready: Cache::new(
                1,
                3,
                16 * 1024 * 1024,
                Duration::from_secs(180),
                |source: &Arc<Source>| {
                    source
                        .progress
                        .borrow()
                        .head
                        .as_ref()
                        .map_or(0, |head| head.prefix as usize)
                },
            ),
        }
    }

    pub async fn check(&self, raw: &str, mode: Mode, open: bool) -> Result<Selection> {
        let loopback = self
            .origin
            .fixture_range
            .as_ref()
            .filter(|range| range.address == raw)
            .map(|range| range.url.clone());
        let real_fixture = loopback.is_some();
        let url = loopback.map_or_else(|| net::resolve(raw, None), Ok)?;
        let fixture = self.origin.fixture.is_some()
            && url.host_str() == Some(crate::fixture::HOST)
            && !url.path().starts_with("/public/");
        let container = if real_fixture {
            Container::Mp4
        } else if fixture {
            if url.path().ends_with(".mp4") {
                Container::Mp4
            } else if url.path().ends_with(".webm") {
                Container::Webm
            } else {
                return Err(not_applicable("离线样片不是 MP4 或 WebM。").into());
            }
        } else {
            return Err(not_applicable("该地址不属于离线范围样片。").into());
        };
        let cold = fixture && url.path() != "/handoff.mp4";
        let key = Key {
            url,
            mode: if real_fixture { Mode::Direct } else { mode },
        };
        let (source, work) = {
            let mut current = self.current.lock().unwrap();
            current.retain(|_, source| source.strong_count() > 0);
            let mut joined = None;
            if let Some(source) = current.get(&key).and_then(Weak::upgrade) {
                // Claim the ticket before inspecting the progress snapshot.
                // A completed fill publishes the final snapshot before its
                // pending ticket is removed from the cache.
                let ticket = self.ready.join(&source.id);
                let state = source.progress.borrow();
                if state.failure.is_none()
                    && state.expires.is_none_or(|expiry| expiry > Instant::now())
                {
                    if let (Some(head), Some(_)) = (&state.head, state.expires) {
                        let head = head.clone();
                        drop(state);
                        return Ok(Selection {
                            head,
                            source,
                            work: None,
                            replay: Mutex::default(),
                        });
                    }
                    if (!open || cold || state.head.is_some())
                        && let Some(ticket) = ticket
                    {
                        drop(state);
                        joined = Some((source, ticket));
                    }
                }
            }
            if let Some(joined) = joined {
                joined
            } else {
                if open && !cold {
                    return Err(
                        not_applicable("片头还没收到可验证的范围响应，使用原媒体地址。").into(),
                    );
                }
                let source = Arc::new(Source {
                    id: self.ids.fetch_add(1, Ordering::Relaxed),
                    key: key.clone(),
                    container,
                    progress: watch::channel(Progress::default()).0,
                });
                let origin = self.origin.clone();
                let entry = source.clone();
                let work = self.ready.load(source.id, move || async move {
                    let transferred =
                        tokio::time::timeout(Duration::from_secs(24), fill(&origin, &entry))
                            .await
                            .map_err(|_| anyhow!("片头缓存读取超时。"))
                            .and_then(|result| result)
                            .map_err(Failure::classify);
                    if let Err(failure) = &transferred {
                        entry
                            .progress
                            .send_modify(|state| state.failure = Some(failure.clone()));
                    }
                    transferred?;
                    Ok(entry)
                })?;
                current.insert(key, Arc::downgrade(&source));
                (source, work)
            }
        };
        let mut sub = source.progress.subscribe();
        let head = tokio::select! {
            ready = sub.wait_for(|state| state.failure.is_some() || if open { state.head.is_some() } else { state.info.is_some() }) => {
                let state = ready.context("片头缓存状态已经关闭。")?;
                if let Some(failure) = &state.failure { return Err(failure.clone().into()); }
                state.head.as_ref().context("片头没有范围元数据。")?.clone()
            }
            complete = work.clone().get() => {
                complete?;
                source.progress.borrow().head.as_ref().context("片头没有范围元数据。")?.clone()
            }
        };
        Ok(Selection {
            head,
            source,
            work: Some(work),
            replay: Mutex::default(),
        })
    }

    pub async fn range(&self, selected: &Selection, from: u64, to: u64) -> Result<Incoming> {
        let source = &selected.source;
        let response = self
            .origin
            .get(
                &source.key.url,
                source.key.mode,
                Some((from, Some(to))),
                Some(&selected.head.version),
                Use::File,
            )
            .await?;
        validate(&response, source, from, to, Some(&selected.head))?;
        Ok(response)
    }

    pub fn invalidate(&self, selected: &Selection, error: Failure) {
        let source = &selected.source;
        source
            .progress
            .send_modify(|state| state.failure = Some(error));
        *selected.replay.lock().unwrap() = Replay::default();
        let mut current = self.current.lock().unwrap();
        if current
            .get(&source.key)
            .is_some_and(|entry| entry.ptr_eq(&Arc::downgrade(source)))
        {
            current.remove(&source.key);
        }
    }
}

fn validate(
    response: &Incoming,
    source: &Source,
    from: u64,
    to: u64,
    prior: Option<&Head>,
) -> Result<Head> {
    let invalid = || not_applicable("源站没有返回可验证的文件范围、类型或版本。");
    let range = response.content_range().ok_or_else(invalid)?;
    let mime = response.mime();
    let no_store = response
        .headers
        .get_all(header::CACHE_CONTROL)
        .iter()
        .any(|line| {
            line.to_str().is_ok_and(|text| {
                text.split(',')
                    .any(|directive| directive.trim().eq_ignore_ascii_case("no-store"))
            })
        });
    ensure!(
        response.status == StatusCode::PARTIAL_CONTENT
            && range.from == from
            && range.to == to.min(range.total - 1)
            && response.length() == Some(range.len())
            && !no_store
            && response.identity()
            && (mime == "application/octet-stream" || mime == source.container.mime()),
        invalid()
    );
    let version = response.etag().ok_or_else(invalid)?;
    if let Some(previous) = prior {
        ensure!(
            previous.total == range.total && previous.version == version,
            "源站文件长度或版本已改变。"
        );
    }
    Ok(Head {
        total: range.total,
        prefix: range.to + 1,
        mime: source.container.mime(),
        version,
    })
}

async fn fill(origin: &Origin, source: &Source) -> Result<()> {
    let mut response = origin
        .get(
            &source.key.url,
            source.key.mode,
            Some((0, Some(WINDOW - 1))),
            None,
            Use::File,
        )
        .await?;
    let head = validate(&response, source, 0, WINDOW - 1, None)?;
    source
        .progress
        .send_modify(|state| state.head = Some(head.clone()));
    let mut index = BytesMut::new();
    let mut published = 0;
    let mut received = 0;
    let mut compatible = false;
    while let Some(data) = response.next().await? {
        received += data.len() as u64;
        ensure!(received <= head.prefix, "文件片头超出了申报范围。");
        index.extend_from_slice(&data);
        if !compatible && (index.len() >= BLOCK || received == head.prefix) {
            let info = match source.container {
                Container::Mp4 => mp4_info(&index, head.prefix as usize)?,
                Container::Webm => Some(webm_info(&index, head.total)?),
            };
            if let Some(mut info) = info {
                compatible = true;
                assign_tier(&mut info);
                source.progress.send_modify(|state| state.info = Some(info));
            }
        }
        if compatible {
            let mut complete = Vec::new();
            while index.len() >= BLOCK || received == head.prefix && !index.is_empty() {
                complete.push(index.split_to(index.len().min(BLOCK)).freeze());
                published += complete.last().unwrap().len() as u64;
            }
            if !complete.is_empty() {
                source
                    .progress
                    .send_modify(|state| state.blocks.extend(complete));
            }
        }
    }
    ensure!(
        compatible,
        not_applicable("文件片头没有完整的前置视频索引。")
    );
    ensure!(
        received == head.prefix && published == head.prefix,
        "文件片头范围没有完整接收。"
    );
    source
        .progress
        .send_modify(|state| state.expires = Some(Instant::now() + Duration::from_secs(180)));
    Ok(())
}

fn atom(data: &[u8]) -> Option<(&[u8], usize, usize)> {
    let prefix = data.get(..8)?;
    let size = u32::from_be_bytes(prefix[..4].try_into().ok()?) as usize;
    if size == 1 {
        let real = u64::from_be_bytes(data.get(8..16)?.try_into().ok()?);
        return Some((&prefix[4..8], 16, usize::try_from(real).ok()?));
    }
    Some((&prefix[4..8], 8, size))
}

fn find_atom<'a>(mut data: &'a [u8], name: &[u8]) -> Option<&'a [u8]> {
    while let Some((kind, offset, size)) = atom(data) {
        if size < offset || size > data.len() {
            return None;
        }
        if name == kind {
            return Some(&data[offset..size]);
        }
        data = &data[size..];
    }
    None
}

fn mp4_info(mut data: &[u8], mut limit: usize) -> Result<Option<Info>> {
    let invalid = || not_applicable("MP4 不是可预读的前置索引视频。");
    for index in 0..256 {
        let Some((kind, offset, size)) = atom(data) else {
            return Ok(None);
        };
        ensure!(
            (offset..=limit).contains(&size) && kind != b"mdat",
            invalid()
        );
        if index == 0 {
            ensure!(kind == b"ftyp" && size >= 12, invalid());
            let Some(brand) = data.get(offset..offset + 3) else {
                return Ok(None);
            };
            ensure!(!matches!(brand, b"M4A" | b"M4B" | b"M4P"), invalid());
        }
        if size > data.len() {
            return Ok(None);
        }
        if kind == b"moov" {
            let body = &data[offset..size];
            let mut info = Info::default();
            if let Some(mut movie) = find_atom(body, b"mvhd")
                && movie.len() >= 20
            {
                let version = movie[0];
                if version == 0 {
                    movie.advance(12);
                    let scale = movie.get_u32();
                    let duration = movie.get_u32();
                    if scale != 0 && duration != u32::MAX {
                        info.seconds = f64::from(duration) / f64::from(scale);
                    }
                } else if version == 1 && movie.len() >= 32 {
                    movie.advance(20);
                    let scale = movie.get_u32();
                    let duration = movie.get_u64();
                    if scale != 0 && duration != u64::MAX {
                        info.seconds = duration as f64 / f64::from(scale);
                    }
                }
            }
            let mut children = body;
            while let Some((child, offset, size)) = atom(children) {
                ensure!((offset..=children.len()).contains(&size), invalid());
                let contents = &children[offset..size];
                children = &children[size..];
                if child != b"trak" {
                    continue;
                }
                let Some(media) = find_atom(contents, b"mdia") else {
                    continue;
                };
                if find_atom(media, b"hdlr").and_then(|handler| handler.get(8..12)) != Some(b"vide")
                {
                    continue;
                }
                if let Some(track) = find_atom(contents, b"tkhd")
                    && track.len() >= 8
                {
                    let mut size = &track[track.len() - 8..];
                    info.width = size.get_u32() >> 16;
                    info.height = size.get_u32() >> 16;
                }
                let codec = find_atom(media, b"minf")
                    .and_then(|minf| find_atom(minf, b"stbl"))
                    .and_then(|table| find_atom(table, b"stsd"))
                    .and_then(|desc| desc.get(12..16));
                info.codec = match codec {
                    Some(b"avc1" | b"avc3") => "H.264",
                    Some(b"hvc1" | b"hev1") => "H.265",
                    Some(b"vp09") => "VP9",
                    Some(b"av01") => "AV1",
                    Some(b"mp4v") => "MPEG-4",
                    _ => "",
                }
                .to_owned();
                return Ok(Some(info));
            }
            return Err(invalid().into());
        }
        data = &data[size..];
        limit -= size;
    }
    Err(invalid().into())
}
