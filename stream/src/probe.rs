use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use bytes::Bytes;
use http::StatusCode;
use url::Url;

use crate::cache::Cache;
use crate::net::{self, Origin, Use};
use crate::protection::Plan;
use crate::{Failure, Info, quality};

const HEAD: usize = 4096;
const CHUNK: u64 = 16 * 1024;

pub struct FileProbe {
    origin: Arc<Origin>,
    results: Arc<Cache<(Url, Plan), Info>>,
}

impl FileProbe {
    pub fn new(origin: Arc<Origin>) -> Self {
        Self {
            origin,
            results: Cache::new(4, 128, 128, Duration::from_secs(55), |_| 1),
        }
    }

    pub async fn check(&self, raw: &str, mode: Plan) -> Result<Info> {
        let url = net::resolve(raw, None)?;
        let mode = mode.at(&url)?;
        let origin = self.origin.clone();
        let info = self
            .results
            .load((url.clone(), mode.clone()), move || async move {
                tokio::time::timeout(Duration::from_secs(9), inspect(&origin, &url, mode))
                    .await
                    .context("文件视频头核验超时。")?
            })?
            .get()
            .await?;
        Ok((*info).clone())
    }
}

async fn inspect(origin: &Origin, url: &Url, mode: Plan) -> Result<Info> {
    let mut response = origin
        .get(
            url,
            mode.clone(),
            Some((0, Some(HEAD as u64 - 1))),
            None,
            Use::Probe,
        )
        .await?;
    let length = response.length();
    let range = if response.status == StatusCode::PARTIAL_CONTENT {
        let range = response
            .content_range()
            .context("片源探测响应缺少有效的字节范围。")?;
        ensure!(
            range.from == 0
                && range.to < HEAD as u64
                && length.is_none_or(|length| length == range.len()),
            "片源没有返回请求的视频头范围。"
        );
        Some(range)
    } else {
        None
    };
    let total = range.map_or(length, |range| Some(range.total));
    ensure!(
        total.is_none_or(|length| length >= 512_000),
        "文件太短，不是有效正片。"
    );
    let tag = response.etag();
    let head = response.read(HEAD, true).await?;
    if let Some(range) = range {
        ensure!(range.len() == head.len() as u64, "视频头响应长度不符。");
    }
    ensure!(head.len() >= 48, "片源返回的视频头不完整。");
    let mp4 = head.get(4..8) == Some(b"ftyp") && !matches!(&head[8..11], b"M4A" | b"M4B" | b"M4P");
    let ebml = head.starts_with(b"\x1a\x45\xdf\xa3");
    let avi = head.starts_with(b"RIFF") && head.get(8..12) == Some(b"AVI ");
    ensure!(
        mp4 || ebml || avi || head.starts_with(b"OggS"),
        "片源没有返回已支持的视频容器。"
    );
    if !mp4 {
        let mut info = if let (true, Some(total)) = (ebml, total) {
            webm_info(&head, total).unwrap_or_default()
        } else {
            Info::default()
        };
        assign_tier(&mut info);
        return Ok(info);
    }
    let landed = response.url;
    let mut reader = Reader {
        origin,
        url: landed,
        mode,
        tag,
        length: total,
        blocks: vec![(0, head)],
        remaining: 3,
        boxes: 512,
    };
    match tokio::time::timeout(Duration::from_secs(2), read_mp4(&mut reader)).await {
        Ok(Ok(mut info)) => {
            assign_tier(&mut info);
            Ok(info)
        }
        Ok(Err(SampleError::Invalid)) => bail!("MP4 的视频索引损坏，或文件没有视频轨。"),
        // The old client still accepts a valid container header when the
        // server cannot supply the optional sparse reads for measurement.
        Ok(Err(SampleError::Unavailable)) | Err(_) => Ok(Info::default()),
    }
}

pub(crate) fn assign_tier(info: &mut Info) {
    if info.width > 0 && info.height > 0 {
        info.measured = true;
        let tier = quality(info.width, info.height);
        info.tiers = vec![tier];
        info.measured_tiers = info.tiers.clone();
    }
}

#[derive(Clone, Copy)]
struct Atom {
    name: [u8; 4],
    data: u64,
    end: u64,
}

struct Reader<'a> {
    origin: &'a Origin,
    url: Url,
    mode: Plan,
    tag: Option<String>,
    length: Option<u64>,
    blocks: Vec<(u64, Bytes)>,
    remaining: u8,
    boxes: u16,
}

enum SampleError {
    Invalid,
    Unavailable,
}

impl Reader<'_> {
    async fn read(&mut self, from: u64, count: usize) -> std::result::Result<Bytes, SampleError> {
        for (offset, bytes) in &self.blocks {
            if let Some(at) = from
                .checked_sub(*offset)
                .and_then(|at| usize::try_from(at).ok())
                && bytes.len().saturating_sub(at) >= count
            {
                return Ok(bytes.slice(at..at + count));
            }
        }
        let Some(total) = self.length else {
            return Err(SampleError::Unavailable);
        };
        if self.remaining == 0 {
            return Err(SampleError::Unavailable);
        }
        self.remaining -= 1;
        let size = total.saturating_sub(from).min(CHUNK);
        if size < count as u64 {
            return Err(SampleError::Invalid);
        }
        let end = from + size - 1;
        let mut response = self
            .origin
            .get(
                &self.url,
                self.mode.clone(),
                Some((from, Some(end))),
                self.tag.as_deref(),
                Use::Probe,
            )
            .await
            .map_err(|_| SampleError::Unavailable)?;
        if response.status != StatusCode::PARTIAL_CONTENT
            || response.url != self.url
            || response
                .content_range()
                .is_none_or(|range| range.from != from || range.to != end || range.total != total)
            || response.length().is_some_and(|length| length != size)
        {
            return Err(SampleError::Unavailable);
        }
        let tag = response.etag();
        if self.tag.is_some() && tag != self.tag {
            return Err(SampleError::Unavailable);
        }
        if self.tag.is_none() {
            self.tag = tag;
        }
        let data = response
            .read(size as usize, false)
            .await
            .map_err(|_| SampleError::Unavailable)?;
        if data.len() as u64 != size {
            return Err(SampleError::Unavailable);
        }
        let sample = data.slice(..count);
        self.blocks.push((from, data));
        Ok(sample)
    }

    async fn atom(&mut self, at: u64, end: u64) -> std::result::Result<Option<Atom>, SampleError> {
        let available = end - at;
        if available == 0 {
            return Ok(None);
        }
        if available < 8 || self.boxes == 0 {
            return Err(SampleError::Invalid);
        }
        self.boxes -= 1;
        let header = self.read(at, 8).await?;
        let name = header[4..8].try_into().unwrap();
        let first = u32::from_be_bytes(header[..4].try_into().unwrap());
        let (size, prefix) = match first {
            0 => (available, 8),
            1 if available >= 16 => (
                u64::from_be_bytes(self.read(at + 8, 8).await?[..].try_into().unwrap()),
                16,
            ),
            1 => return Err(SampleError::Invalid),
            length => (u64::from(length), 8),
        };
        if size < prefix || size > available {
            return Err(SampleError::Invalid);
        }
        Ok(Some(Atom {
            name,
            data: at + prefix,
            end: at + size,
        }))
    }

    async fn find(
        &mut self,
        parent: Atom,
        name: &[u8; 4],
    ) -> std::result::Result<Option<Atom>, SampleError> {
        let mut at = parent.data;
        while let Some(child) = self.atom(at, parent.end).await? {
            if child.name == *name {
                return Ok(Some(child));
            }
            at = child.end;
        }
        Ok(None)
    }

    async fn child(
        &mut self,
        parent: Atom,
        name: &[u8; 4],
    ) -> std::result::Result<Atom, SampleError> {
        self.find(parent, name).await?.ok_or(SampleError::Invalid)
    }
}

async fn read_mp4(reader: &mut Reader<'_>) -> std::result::Result<Info, SampleError> {
    let total = reader.length.unwrap_or(u64::MAX);
    let root = Atom {
        name: *b"root",
        data: 0,
        end: total,
    };
    let movie = reader.child(root, b"moov").await?;
    let mut at = movie.data;
    while let Some(track) = reader.atom(at, movie.end).await? {
        at = track.end;
        if track.name != *b"trak" {
            continue;
        }
        let Some(media) = reader.find(track, b"mdia").await? else {
            continue;
        };
        let Some(handler) = reader.find(media, b"hdlr").await? else {
            continue;
        };
        if handler.end - handler.data < 12 {
            return Err(SampleError::Invalid);
        }
        if reader.read(handler.data + 8, 4).await?.as_ref() != b"vide" {
            continue;
        }
        let media_info = reader.child(media, b"minf").await?;
        let table = reader.child(media_info, b"stbl").await?;
        let desc = reader.child(table, b"stsd").await?;
        if desc.end - desc.data < 8 {
            return Err(SampleError::Invalid);
        }
        let fields = reader.read(desc.data, 8).await?;
        if fields[..4] != [0; 4] || fields[4..] == [0; 4] {
            return Err(SampleError::Invalid);
        }
        let sample = reader
            .atom(desc.data + 8, desc.end)
            .await?
            .ok_or(SampleError::Invalid)?;
        let codec = match &sample.name {
            b"avc1" | b"avc3" => "H.264",
            b"hvc1" | b"hev1" => "H.265",
            b"av01" => "AV1",
            b"vp09" => "VP9",
            b"vp08" => "VP8",
            b"mp4v" => "MPEG-4",
            _ => return Ok(Info::default()),
        };
        if sample.end - sample.data < 78 {
            return Err(SampleError::Invalid);
        }
        let fields = reader.read(sample.data + 24, 4).await?;
        let width = u32::from(u16::from_be_bytes(fields[..2].try_into().unwrap()));
        let height = u32::from(u16::from_be_bytes(fields[2..].try_into().unwrap()));
        if !(16..=16384).contains(&width) || !(16..=16384).contains(&height) {
            return Err(SampleError::Invalid);
        }
        return Ok(Info {
            width,
            height,
            codec: codec.to_owned(),
            ..Info::default()
        });
    }
    Err(SampleError::Invalid)
}

fn vint(data: &mut &[u8], id: bool) -> Option<u64> {
    let first = *data.first()?;
    if first == 0 {
        return None;
    }
    let width = first.leading_zeros() as usize + 1;
    if width > data.len() || id && width > 4 {
        return None;
    }
    let mut value = u64::from(if id {
        first
    } else {
        first & ((0xff_u16 >> width) as u8)
    });
    for byte in &data[1..width] {
        value = (value << 8) | u64::from(*byte);
    }
    *data = &data[width..];
    (id || value != (1 << (width * 7)) - 1).then_some(value)
}

fn element<'a>(data: &mut &'a [u8]) -> Option<(u64, &'a [u8])> {
    let id = vint(data, true)?;
    let len = usize::try_from(vint(data, false)?).ok()?;
    let (value, rest) = data.split_at_checked(len)?;
    *data = rest;
    Some((id, value))
}

fn int(data: &[u8]) -> Option<u64> {
    (1..=8).contains(&data.len()).then(|| {
        data.iter()
            .fold(0_u64, |value, byte| (value << 8) | u64::from(*byte))
    })
}

pub(crate) fn webm_info(mut data: &[u8], total: u64) -> Result<Info> {
    let invalid = || Failure::new("not-applicable", "WebM 不是可预读的有限长度视频文件。");
    let initial = data.len();
    let (id, mut head) = element(&mut data).ok_or_else(invalid)?;
    ensure!(id == 0x1a45dfa3 && head.len() <= 4096, invalid());
    let mut doc = None;
    while let Some((id, field)) = element(&mut head) {
        if id == 0x4282 {
            ensure!(doc.replace(field).is_none(), invalid());
        }
    }
    ensure!(doc == Some(b"webm") && head.is_empty(), invalid());
    ensure!(vint(&mut data, true) == Some(0x18538067), invalid());
    let size = vint(&mut data, false).ok_or_else(invalid)?;
    ensure!(size == total - (initial - data.len()) as u64, invalid());
    let mut info = Info::default();
    let mut have_info = false;
    let mut have_video = false;
    for _ in 0..64 {
        let Some((id, mut body)) = element(&mut data) else {
            break;
        };
        match id {
            0x1549a966 => {
                let mut scale = 1_000_000;
                let mut duration = 0.0;
                while let Some((tag, value)) = element(&mut body) {
                    match (tag, value.len()) {
                        (0x2ad7b1, _) => scale = int(value).ok_or_else(invalid)?,
                        (0x4489, 4) => {
                            duration = f64::from(f32::from_be_bytes(value.try_into().unwrap()))
                        }
                        (0x4489, 8) => duration = f64::from_be_bytes(value.try_into().unwrap()),
                        _ => {}
                    }
                }
                if duration.is_finite() && duration > 0.0 {
                    info.seconds = duration * scale as f64 / 1_000_000_000.0;
                }
                have_info = true;
            }
            0x1654ae6b => {
                while let Some((tag, mut track)) = element(&mut body) {
                    if tag != 0xae {
                        continue;
                    }
                    let mut video = false;
                    let mut format = b"".as_slice();
                    let mut details = b"".as_slice();
                    while let Some((field, value)) = element(&mut track) {
                        match field {
                            0x83 => video = value == [1],
                            0x86 => format = value,
                            0xe0 => details = value,
                            _ => {}
                        }
                    }
                    if !video || !format.starts_with(b"V_") {
                        continue;
                    }
                    have_video = true;
                    info.codec = match format {
                        b"V_VP8" => "VP8",
                        b"V_VP9" => "VP9",
                        b"V_AV1" => "AV1",
                        _ => "",
                    }
                    .to_owned();
                    while let Some((tag, field)) = element(&mut details) {
                        match tag {
                            0xb0 => {
                                info.width = int(field)
                                    .and_then(|value| value.try_into().ok())
                                    .unwrap_or_default()
                            }
                            0xba => {
                                info.height = int(field)
                                    .and_then(|value| value.try_into().ok())
                                    .unwrap_or_default()
                            }
                            _ => {}
                        }
                    }
                    break;
                }
            }
            0x1f43b675 => break,
            _ => {}
        }
        if have_info && have_video {
            return Ok(info);
        }
    }
    Err(invalid().into())
}
