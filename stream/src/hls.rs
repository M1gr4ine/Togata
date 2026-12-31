use std::collections::{BTreeSet, HashMap, HashSet};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, ensure};
use bytes::{Bytes, BytesMut};
use http::StatusCode;
use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};
use url::Url;

use crate::cache::{Cache, Ticket};
use crate::net::{self, Incoming, Origin, Use};
use crate::protection::Plan;
use crate::{Info, Subtitle, quality, transport};

const MANIFEST_LIMIT: usize = 1024 * 1024;
pub(crate) const PROBE: usize = 64 * 1024;
const ORDINARY: usize = 12 * 1024 * 1024;
pub(crate) const LARGE: usize = 32 * 1024 * 1024;
const TTL: Duration = Duration::from_secs(90);

#[derive(Clone, Eq, Hash, PartialEq)]
struct Key {
    url: Url,
    target: u32,
    plan: Plan,
}

pub struct Part {
    pub url: Url,
    pub start: f64,
    pub length: f64,
    breaks: u32,
    pub(crate) after_break: bool,
}

pub struct Playlist {
    pub parts: Vec<Part>,
    pub seconds: f64,
    pub resets: u32,
    target: u32,
    sequence: u64,
}

impl Playlist {
    pub fn segment_at(&self, seconds: f64) -> usize {
        self.parts
            .partition_point(|part| part.start <= seconds)
            .saturating_sub(1)
    }

    pub fn render(&self) -> Bytes {
        use std::fmt::Write;
        let mut output = format!(
            "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:{}\n#EXT-X-MEDIA-SEQUENCE:{}\n",
            self.target, self.sequence
        );
        for (index, part) in self.parts.iter().enumerate() {
            for _ in 0..part.breaks {
                output.push_str("#EXT-X-DISCONTINUITY\n");
            }
            writeln!(output, "#EXTINF:{:.9},\n{index}.ts", part.length).unwrap();
        }
        output.push_str("#EXT-X-ENDLIST\n");
        Bytes::from(output)
    }
}

pub struct Caption {
    group: String,
    pub source: Url,
    meta: Subtitle,
}

struct Variant {
    url: Url,
    width: u32,
    height: u32,
    bandwidth: u64,
    captions: Option<String>,
}

pub struct Asset {
    key: Key,
    id: u64,
    pub list: Playlist,
    probe: Probe,
    pub info: Info,
    pub captions: Vec<Caption>,
    tail: watch::Sender<bool>,
}

impl Asset {
    pub fn automatic(&self) -> bool {
        self.key.plan.mode == net::Mode::Auto
    }

    pub fn first_pts(&self) -> Option<i64> {
        transport::pts(&self.probe.bytes)
    }
}

struct Probe {
    bytes: Bytes,
    total: Option<u64>,
    tag: Option<String>,
    video: Option<transport::Video>,
}

pub struct Hls {
    pub origin: Arc<Origin>,
    output: mpsc::UnboundedSender<Value>,
    ids: AtomicU64,
    checks: Arc<Cache<Key, Asset>>,
    segments: Arc<Cache<(u64, usize), Bytes>>,
    warms: Arc<Cache<u64, ()>>,
    subtitles: Arc<Cache<(u64, usize), Bytes>>,
}

impl Hls {
    pub fn new(origin: Arc<Origin>, output: mpsc::UnboundedSender<Value>) -> Self {
        Self {
            origin,
            output,
            ids: AtomicU64::new(1),
            checks: Cache::new(4, 8, 8, TTL, |_| 1),
            segments: Cache::new(3, 4, 48 * 1024 * 1024, TTL, Bytes::len),
            warms: Cache::new(1, 0, 0, TTL, |_| 0),
            subtitles: Cache::new(2, 4, 8 * 1024 * 1024, TTL, Bytes::len),
        }
    }

    pub async fn check(&self, url: &str, target: u32, plan: Plan) -> Result<Arc<Asset>> {
        let url = net::resolve(url, None)?;
        let key = Key {
            plan: plan.at(&url)?,
            url,
            target,
        };
        let output = self.output.clone();
        let origin = self.origin.clone();
        let id = self.ids.fetch_add(1, Ordering::Relaxed);
        let ticket = self.checks.load(key.clone(), move || async move {
            tokio::time::timeout(Duration::from_secs(14), inspect(origin, key, id, &output))
                .await
                .context("HLS 核验超时。")?
        })?;
        ticket.get().await
    }

    pub fn segment(
        &self,
        asset: Arc<Asset>,
        index: usize,
        buffer: Option<net::PlaybackBuffer>,
    ) -> Result<Ticket<Bytes>> {
        let origin = self.origin.clone();
        self.segments.load((asset.id, index), move || async move {
            tokio::time::timeout(
                Duration::from_secs(22),
                fetch_segment(&origin, &asset, index, buffer),
            )
            .await
            .context("HLS 分片读取超时。")?
        })
    }

    pub fn join(&self, asset: &Asset, index: usize) -> Option<Ticket<Bytes>> {
        self.segments.join(&(asset.id, index))
    }

    pub async fn warm(self: &Arc<Self>, asset: Arc<Asset>) -> Result<()> {
        let hls = self.clone();
        let ticket = self.warms.load(asset.id, move || async move {
            let prepare = async {
                let first = hls.segment(asset.clone(), 0, None)?.get();
                let one_only = asset.list.parts.len() == 1
                    || asset.probe.video.is_some_and(transport::Video::wide)
                        && asset
                            .probe
                            .total
                            .is_none_or(|length| length > ORDINARY as u64);
                if one_only {
                    first.await?;
                    return Ok(());
                }
                let mut tail = asset.tail.subscribe();
                tokio::pin!(first);
                tokio::select! {
                    result = &mut first => { result?; hls.segment(asset, 1, None)?.get().await?; }
                    completion = async { tail.wait_for(|tail| *tail).await.map(|_| ()) } => {
                        completion.context("预热状态已关闭。")?;
                        let next = hls.segment(asset, 1, None)?.get();
                        tokio::try_join!(first, next)?;
                    }
                }
                Ok(())
            };
            tokio::time::timeout(Duration::from_secs(24), prepare)
                .await
                .context("HLS 预热超时。")?
        })?;
        ticket.get().await?;
        Ok(())
    }

    pub async fn caption(&self, asset: Arc<Asset>, index: usize) -> Result<Arc<Bytes>> {
        let origin = self.origin.clone();
        self.subtitles
            .load((asset.id, index), move || async move {
                let source = &asset.captions[index].source;
                crate::captions::load(&origin, &asset, source, &asset.key.plan).await
            })?
            .get()
            .await
    }

    pub fn invalidate(&self, asset: &Arc<Asset>) {
        self.checks.invalidate(&asset.key, asset);
    }
}

fn ignored(line: &str) -> bool {
    line.starts_with('#') && !line.starts_with("#EXT")
        || line == "#EXT-X-INDEPENDENT-SEGMENTS"
        || line.starts_with("#EXT-X-VERSION:")
}

pub fn lines(text: &str) -> Result<Vec<&str>> {
    ensure!(
        text.bytes().filter(|&b| b == b'\n').count() <= 20_000,
        "播放清单行数超限。"
    );
    let lines = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>();
    ensure!(
        lines.first() == Some(&"#EXTM3U")
            && lines
                .iter()
                .all(|line| line.len() <= 8192 && !line.chars().any(char::is_control)),
        "无效的 HLS 播放清单。"
    );
    Ok(lines)
}

pub fn playlist(base: &Url, lines: &[&str], captions: bool) -> Result<Playlist> {
    let max_seconds = if captions { 86400 } else { 180 };
    let max_parts = if captions { 64 } else { 6000 };
    let mut output = Playlist {
        parts: Vec::new(),
        seconds: 0.0,
        resets: 0,
        target: 0,
        sequence: 0,
    };
    let mut pending = None;
    let mut ends = false;
    let mut longest = 0.0_f64;
    let mut discontinuities = 0;
    let mut url_bytes = 0;
    for &line in &lines[1..] {
        if ignored(line) {
            continue;
        }
        ensure!(!ends, "播放清单结束后还有数据。");
        if !line.starts_with('#') {
            let length = pending.take().context("HLS 分片没有时长。")?;
            let url = net::resolve(line, Some(base))?;
            url_bytes += url.as_str().len();
            ensure!(
                output.parts.len() < max_parts && url_bytes <= MANIFEST_LIMIT,
                "HLS 分片链接过多。"
            );
            // A discontinuity applies to the next segment. Some VOD playlists
            // leave a final marker before ENDLIST with no following segment.
            output.resets += discontinuities;
            output.parts.push(Part {
                url,
                start: output.seconds,
                length,
                breaks: discontinuities,
                after_break: output.resets > 0,
            });
            output.seconds += length;
            longest = longest.max(length);
            discontinuities = 0;
            continue;
        }
        if matches!(line, "#EXT-X-PLAYLIST-TYPE:VOD" | "#EXT-X-KEY:METHOD=NONE")
            || line.starts_with("#EXT-X-PROGRAM-DATE-TIME:")
        {
            continue;
        }
        if line == "#EXT-X-ENDLIST" {
            ends = true;
            continue;
        }
        if line == "#EXT-X-DISCONTINUITY" {
            discontinuities += 1;
            continue;
        }
        let invalid = || anyhow!("仅支持未加密、独立 TS 分片和完整点播清单。");
        let (tag, value) = line.split_once(':').ok_or_else(invalid)?;
        match tag {
            "#EXTINF" if pending.is_none() => {
                let duration = value.split_once(',').map_or(value, |(time, _)| time);
                ensure!(
                    duration.bytes().all(|c| c.is_ascii_digit() || c == b'.'),
                    invalid()
                );
                let duration = duration.parse::<f64>().map_err(|_| invalid())?;
                ensure!(
                    (0.001..=f64::from(max_seconds)).contains(&duration),
                    invalid()
                );
                pending = Some(duration);
            }
            "#EXT-X-MEDIA-SEQUENCE" => {
                output.sequence = value.parse().map_err(|_| invalid())?;
                ensure!(output.sequence < 1 << 52, invalid());
            }
            "#EXT-X-TARGETDURATION" => {
                output.target = value.parse().map_err(|_| invalid())?;
                ensure!((1..=max_seconds).contains(&output.target), invalid());
            }
            _ => return Err(invalid()),
        }
    }
    ensure!(
        ends && pending.is_none()
            && !output.parts.is_empty()
            && output.seconds <= 86400.0,
        "HLS 清单不是完整且有限时长的点播。"
    );
    output.target = output.target.max(longest.ceil() as u32);
    Ok(output)
}

pub fn attributes(mut input: &str) -> Result<HashMap<&str, &str>> {
    let error = || anyhow!("HLS 轨道属性不合法或重复。");
    let mut fields = HashMap::new();
    while !input.is_empty() {
        let (key, after) = input.split_once('=').ok_or_else(error)?;
        ensure!(
            !key.is_empty()
                && key
                    .bytes()
                    .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit() || byte == b'-'),
            error()
        );
        let end = if let Some(quoted) = after.strip_prefix('"') {
            quoted.find('"').map(|at| at + 2).ok_or_else(error)?
        } else {
            after.find(',').unwrap_or(after.len())
        };
        let value = &after[..end];
        ensure!(
            !value.is_empty() && fields.insert(key, value).is_none(),
            error()
        );
        if end == after.len() {
            return Ok(fields);
        }
        input = after[end..].strip_prefix(',').ok_or_else(error)?;
        ensure!(!input.is_empty(), error());
    }
    Ok(fields)
}

fn quoted<'a>(value: Option<&&'a str>) -> Option<&'a str> {
    value?
        .strip_prefix('"')?
        .strip_suffix('"')
        .filter(|text| !text.is_empty())
}

fn rendition(base: &Url, values: HashMap<&str, &str>) -> Result<Option<Caption>> {
    let get = |key| quoted(values.get(key));
    if values.get("TYPE") == Some(&"CLOSED-CAPTIONS") {
        let valid_id = get("INSTREAM-ID").is_some_and(|id| {
            matches!(id, "CC1" | "CC2" | "CC3" | "CC4")
                || id
                    .strip_prefix("SERVICE")
                    .and_then(|number| number.parse::<u8>().ok())
                    .is_some_and(|value| (1..=63).contains(&value))
        });
        ensure!(
            valid_id
                && get("GROUP-ID").is_some()
                && get("NAME").is_some()
                && values.keys().all(|key| matches!(
                    *key,
                    "TYPE"
                        | "GROUP-ID"
                        | "NAME"
                        | "INSTREAM-ID"
                        | "LANGUAGE"
                        | "ASSOC-LANGUAGE"
                        | "DEFAULT"
                        | "AUTOSELECT"
                        | "CHARACTERISTICS"
                )),
            "HLS 内嵌 CC 声明不合法。"
        );
        return Ok(None);
    }
    ensure!(
        values.get("TYPE") == Some(&"SUBTITLES"),
        "HLS 不支持外置音频或视频轨。"
    );
    let (Some(group), Some(name), Some(uri)) = (get("GROUP-ID"), get("NAME"), get("URI")) else {
        return Ok(None);
    };
    let label = name.trim();
    let lang = get("LANGUAGE").unwrap_or("");
    if label.is_empty()
        || label.len() > 128
        || group.len() > 128
        || label.contains("://")
        || label.contains(['<', '>', '{', '}', '\\'])
        || label.chars().any(crate::captions::unsafe_character)
        || lang.len() > 48
        || !lang
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        || values.keys().any(|key| {
            !matches!(
                *key,
                "TYPE"
                    | "GROUP-ID"
                    | "NAME"
                    | "URI"
                    | "LANGUAGE"
                    | "ASSOC-LANGUAGE"
                    | "DEFAULT"
                    | "AUTOSELECT"
                    | "FORCED"
                    | "CHARACTERISTICS"
            )
        })
        || ["DEFAULT", "AUTOSELECT", "FORCED"].iter().any(|key| {
            values
                .get(key)
                .is_some_and(|value| !matches!(*value, "YES" | "NO"))
        })
    {
        return Ok(None);
    }
    let Ok(source) = net::resolve(uri, Some(base)) else {
        return Ok(None);
    };
    let name = label.to_ascii_lowercase();
    let cc = name
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|word| matches!(word, "cc" | "sdh"))
        || ["听障", "聽障", "closed caption", "hearing impaired"]
            .iter()
            .any(|word| name.contains(word))
        || get("CHARACTERISTICS").is_some_and(|characteristics| {
            characteristics.split(',').any(|flag| {
                matches!(
                    flag.trim(),
                    "public.accessibility.describes-music-and-sound"
                        | "public.accessibility.transcribes-spoken-dialog"
                )
            })
        });
    Ok(Some(Caption {
        group: group.to_owned(),
        source,
        meta: Subtitle {
            url: String::new(),
            label: label.to_owned(),
            language: lang.to_owned(),
            cc,
            forced: values.get("FORCED") == Some(&"YES"),
            default: values.get("DEFAULT") == Some(&"YES"),
        },
    }))
}

fn master(base: &Url, lines: &[&str]) -> Result<(Vec<Variant>, Vec<Caption>)> {
    let mut variants = Vec::new();
    let mut tracks: Vec<Caption> = Vec::new();
    let mut entries = lines[1..].iter().copied();
    let mut declarations = 0;
    let mut choices = 0;
    while let Some(line) = entries.next() {
        if ignored(line) {
            continue;
        }
        if let Some(media) = line.strip_prefix("#EXT-X-MEDIA:") {
            declarations += 1;
            ensure!(declarations <= 128, "HLS 轨道声明过多。");
            if let Some(track) = rendition(base, attributes(media)?)?
                && !tracks.iter().any(|old| {
                    old.group == track.group
                        && (old.source == track.source || old.meta.label == track.meta.label)
                })
            {
                tracks.push(track);
            }
            continue;
        }
        choices += 1;
        let info = line
            .strip_prefix("#EXT-X-STREAM-INF:")
            .context("HLS 主清单含不支持的引用或密钥。")?;
        ensure!(choices <= 32, "HLS 主清单视频档位过多。");
        let next = entries
            .next()
            .filter(|next| !next.starts_with('#'))
            .context("HLS 主清单缺少视频地址。")?;
        let url = net::resolve(next, Some(base))?;
        let fields = attributes(info)?;
        if ["AUDIO", "VIDEO", "URI"]
            .iter()
            .any(|field| fields.contains_key(field))
        {
            continue;
        }
        let (width, height) = if let Some(size) = fields.get("RESOLUTION") {
            let (width, height) = size.split_once('x').context("HLS 主清单尺寸无效。")?;
            let dims = (
                width.parse().context("HLS 宽度无效。")?,
                height.parse().context("HLS 高度无效。")?,
            );
            ensure!(
                (1..=16384).contains(&dims.0) && (1..=16384).contains(&dims.1),
                "HLS 主清单尺寸超限。"
            );
            dims
        } else {
            (0, 0)
        };
        let bandwidth = fields
            .get("BANDWIDTH")
            .and_then(|value| value.parse().ok())
            .unwrap_or(0);
        variants.push(Variant {
            url,
            width,
            height,
            bandwidth,
            captions: quoted(fields.get("SUBTITLES")).map(str::to_owned),
        });
    }
    Ok((variants, tracks))
}

async fn inspect(
    origin: Arc<Origin>,
    key: Key,
    id: u64,
    output: &mpsc::UnboundedSender<Value>,
) -> Result<Asset> {
    let (base, text, _) = origin.text(&key.url, &key.plan, MANIFEST_LIMIT).await?;
    let root = lines(&text)?;
    let has_master = root
        .iter()
        .any(|line| line.starts_with("#EXT-X-STREAM-INF:"));
    let (mut options, tracks) = if has_master {
        master(&base, &root)?
    } else {
        (
            vec![Variant {
                url: base.clone(),
                width: 0,
                height: 0,
                bandwidth: 0,
                captions: None,
            }],
            Vec::new(),
        )
    };
    let score = |tier: u32| match tier {
        0 => i32::MIN,
        _ if key.target == 0 => tier as i32,
        _ => -(tier.abs_diff(key.target) as i32),
    };
    options.sort_by_cached_key(|variant| {
        std::cmp::Reverse((
            score(quality(variant.width, variant.height)),
            variant.width * variant.height,
            variant.bandwidth,
        ))
    });
    let mut unique = HashSet::new();
    options.retain(|item| unique.insert(item.url.clone()));
    let master_revision = if options.len() > 1 {
        let mut fingerprint = DefaultHasher::new();
        (base.clone(), text.as_str()).hash(&mut fingerprint);
        format!("{:016x}", fingerprint.finish())
    } else {
        String::new()
    };
    let mut declared = options
        .iter()
        .map(|v| quality(v.width, v.height))
        .collect::<Vec<_>>();
    let mut measured = Vec::new();
    let mut best = None;
    let mut rank = (false, i32::MIN, 0);
    let mut last = None;
    let mut blocked = None;
    let mut cutoff = None;
    for (index, option) in options.iter().take(4).enumerate() {
        let tier = declared[index];
        if key.target == 0 && rank.0 && tier != 0 && (tier as i32) < rank.1 {
            break;
        }
        let candidate = async {
            let list = if has_master {
                let (variant, text, _) =
                    origin.text(&option.url, &key.plan, MANIFEST_LIMIT).await?;
                playlist(&variant, &lines(&text)?, false)?
            } else {
                playlist(&base, &root, false)?
            };
            let probe = probe(&origin, &list.parts[0].url, key.plan.clone()).await?;
            Ok::<_, anyhow::Error>((list, probe))
        };
        let result = if let Some(cutoff) = cutoff {
            let Ok(result) = tokio::time::timeout_at(cutoff, candidate).await else {
                break;
            };
            result
        } else {
            candidate.await
        };
        let (list, probe) = match result {
            Ok(success) => success,
            Err(error) => {
                if crate::Failure::blocked(&error) {
                    blocked = Some(error);
                } else {
                    last = Some(error);
                }
                declared[index] = 0;
                continue;
            }
        };
        let (width, height, codec, verified) = probe
            .video
            .map_or((option.width, option.height, "", false), |video| {
                (video.width, video.height, video.codec, true)
            });
        let actual_tier = quality(width, height);
        declared[index] = actual_tier;
        if verified && actual_tier > 0 {
            measured.push((actual_tier, list.seconds));
        }
        let ordering = (verified, score(actual_tier), width * height);
        if best.is_none() || rank < ordering {
            cutoff.get_or_insert_with(|| tokio::time::Instant::now() + Duration::from_secs(2));
            rank = ordering;
            let kbps = probe
                .total
                .filter(|total| total % 188 == 0 && list.parts[0].length >= 1.0)
                .map_or(0, |length| {
                    (length as f64 * 0.008 / list.parts[0].length) as u32
                });
            let info = Info {
                width,
                height,
                seconds: list.seconds,
                codec: codec.to_owned(),
                measured: verified,
                declared_width: option.width,
                declared_height: option.height,
                master_revision: master_revision.clone(),
                resets: list.resets,
                kbps,
                ..Info::default()
            };
            best = Some((list, probe, info, option.captions.as_deref()));
        }
        if verified && (actual_tier == key.target || key.target == 0 && actual_tier == tier) {
            break;
        }
    }
    let Some((list, probe, mut info, group)) = best else {
        return Err(blocked
            .or(last)
            .unwrap_or_else(|| anyhow!("HLS 主清单没有可用的视频轨。")));
    };
    // A blocked variant does not invalidate a different verified rendition.
    if blocked.is_some() {
        let _ = output.send(json!({"event": "protection", "code": "policy-blocked"}));
    }
    let descending = |tiers: BTreeSet<u32>| tiers.into_iter().rev().collect();
    info.tiers = descending(declared.into_iter().filter(|&tier| tier > 0).collect());
    info.measured_tiers = descending(
        measured
            .into_iter()
            .filter_map(|(tier, seconds)| {
                ((seconds - info.seconds).abs() <= (info.seconds / 1000.0).clamp(3.0, 12.0))
                    .then_some(tier)
            })
            .collect(),
    );
    let captions: Vec<Caption> = tracks
        .into_iter()
        .filter(|track| Some(track.group.as_str()) == group)
        .collect();
    info.subtitles = captions.iter().map(|track| track.meta.clone()).collect();
    Ok(Asset {
        key,
        id,
        list,
        probe,
        info,
        captions,
        tail: watch::channel(false).0,
    })
}

async fn probe(origin: &Origin, url: &Url, mode: Plan) -> Result<Probe> {
    let mut incoming = origin
        .get(
            url,
            mode,
            Some((0, Some(PROBE as u64 - 1))),
            None,
            Use::Segment,
        )
        .await?;
    let range = if incoming.status == StatusCode::PARTIAL_CONTENT {
        let range = incoming
            .content_range()
            .context("HLS 首片探测的 Content-Range 无效。")?;
        ensure!(
            range.from == 0
                && range.to < PROBE as u64
                && incoming.length().is_none_or(|length| length == range.len()),
            "HLS 首片探测没有返回请求的范围。"
        );
        Some(range)
    } else {
        None
    };
    let total = if let Some(range) = range {
        Some(range.total)
    } else {
        incoming.length()
    };
    ensure!(
        total.is_none_or(|length| length <= LARGE as u64),
        "HLS 首分片超过 32 MiB。"
    );
    let tag = incoming.etag();
    let bytes = incoming.read(PROBE, range.is_none()).await?;
    ensure!(
        range.is_none_or(|range| range.len() == bytes.len() as u64),
        "HLS 首片探测正文不完整。"
    );
    transport::verify(&bytes, total == Some(bytes.len() as u64), true)?;
    let video = transport::video(&bytes);
    ensure!(
        total.is_none_or(|length| length <= ORDINARY as u64)
            || video.is_some_and(transport::Video::wide),
        "首片超过 12 MiB，但样本没核实到 2K/4K 视频。"
    );
    Ok(Probe {
        bytes,
        total,
        tag,
        video,
    })
}

async fn read_part(
    incoming: &mut Incoming,
    data: &mut BytesMut,
    limit: usize,
    total: Option<u64>,
    tail: Option<&watch::Sender<bool>>,
    started: Instant,
) -> Result<()> {
    let expected = total.and_then(|value| usize::try_from(value).ok());
    let mut confirmed = expected.is_none_or(|size| size <= ORDINARY);
    while let Some(chunk) = incoming.next().await? {
        ensure!(
            chunk.len() <= limit - data.len(),
            "播放源分片超过申报长度或大小限额。"
        );
        data.extend_from_slice(&chunk);
        if !confirmed && data.len() >= expected.unwrap().min(PROBE) {
            let sample = &data[..data.len().min(PROBE)];
            transport::verify(sample, false, true)?;
            ensure!(
                transport::video(sample).is_some_and(transport::Video::wide),
                "大于 12 MiB 的分片没核实到 2K/4K 视频。"
            );
            confirmed = true;
        }
        if let (Some(size), Some(tail)) = (expected, tail) {
            let remaining = size - data.len();
            let at_tail = remaining <= 2 * 1024 * 1024
                && remaining * 2 <= size
                && started.elapsed().as_secs_f64() * remaining as f64 <= 0.1 * data.len() as f64;
            if at_tail && !*tail.borrow() {
                tail.send_replace(true);
            }
        }
    }
    Ok(())
}

async fn fetch_segment(
    origin: &Origin,
    asset: &Asset,
    index: usize,
    buffer: Option<net::PlaybackBuffer>,
) -> Result<Bytes> {
    let part = &asset.list.parts[index];
    let first = (index == 0).then_some(&asset.probe);
    let tail = (index == 0).then_some(&asset.tail);
    if let Some(sample) = first
        && sample.total == Some(sample.bytes.len() as u64)
    {
        asset.tail.send_replace(true);
        return Ok(sample.bytes.clone());
    }
    let mut data = BytesMut::new();
    let mut version = None;
    let mut total = None;
    if let Some(sample) = first
        && sample.tag.is_some()
        && sample.total.is_some()
    {
        data.extend_from_slice(&sample.bytes);
        version = sample.tag.clone();
        total = sample.total;
    }
    let started = Instant::now();
    let mut complete = None;
    for _ in 0..8 {
        let from = data.len() as u64;
        let requested = (from != 0).then_some((from, total.map(|size| size - 1)));
        let mut incoming = origin
            .get(
                &part.url,
                asset.key.plan.clone(),
                requested,
                version.as_deref(),
                net::Fetch::segment(buffer),
            )
            .await?;
        if incoming.status == StatusCode::OK {
            data.clear();
            total = incoming.length();
            let limit = total.unwrap_or(ORDINARY as u64);
            ensure!(limit <= LARGE as u64, "HLS 分片超过 32 MiB。");
            read_part(
                &mut incoming,
                &mut data,
                limit as usize,
                total,
                tail,
                started,
            )
            .await?;
            ensure!(
                total.is_none_or(|size| data.len() as u64 == size),
                "HLS 分片正文长度不符。"
            );
            complete = Some(incoming);
            break;
        }
        let supplied = incoming
            .content_range()
            .context("HLS 分片的 Content-Range 无效。")?;
        ensure!(
            supplied.from == from
                && supplied.total <= LARGE as u64
                && total.is_none_or(|size| size == supplied.total)
                && incoming
                    .length()
                    .is_none_or(|length| length == supplied.len()),
            "分片响应不连续或长度发生变化。"
        );
        let next_tag = incoming.etag();
        if from > 0 || supplied.to + 1 < supplied.total {
            ensure!(
                next_tag.is_some() && (version.is_none() || next_tag == version),
                "分片续传缺少一致的强 ETag。"
            );
        }
        total = Some(supplied.total);
        version = next_tag;
        read_part(
            &mut incoming,
            &mut data,
            (supplied.to + 1) as usize,
            total,
            tail,
            started,
        )
        .await?;
        ensure!(
            data.len() as u64 == supplied.to + 1,
            "分片续传未完整返回申报范围。"
        );
        if data.len() as u64 == supplied.total {
            if from == 0 {
                complete = Some(incoming);
            }
            break;
        }
    }
    ensure!(
        total.is_none_or(|size| data.len() as u64 == size),
        "HLS 分片未能在 8 次响应内读全。"
    );
    if let Some(sample) = first {
        ensure!(
            data.starts_with(&sample.bytes),
            "HLS 首片和核验样本不一致。"
        );
    }
    if data.len() > ORDINARY {
        ensure!(
            transport::video(&data[..PROBE]).is_some_and(transport::Video::wide),
            "大于 12 MiB 的分片没核实到 2K/4K 视频。"
        );
    }
    transport::verify(&data, true, false)?;
    if let Some(incoming) = complete {
        incoming.finish_segment(part.length, data.len() as u64);
    }
    if index != 0
        && let Some(first) = asset.first_pts()
    {
        transport::align_segment(&mut data, first, part.start, part.after_break);
    }
    if let Some(tail) = tail {
        tail.send_replace(true);
    }
    Ok(data.freeze())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trailing_discontinuity_does_not_create_an_extra_break_or_finish_an_incomplete_vod() {
        let base = Url::parse("https://cdn.example/").unwrap();
        let body = "#EXTM3U\n#EXTINF:2,\n0.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:3,\n1.ts\n#EXT-X-DISCONTINUITY\n";
        let parse = |end: &str| {
            let text = format!("{body}{end}");
            playlist(&base, &lines(&text).unwrap(), false)
        };
        let list = parse("#EXT-X-ENDLIST").unwrap();
        assert_eq!(list.seconds, 5.0);
        assert_eq!(list.resets, 1);
        let rendered = String::from_utf8(list.render().to_vec()).unwrap();
        assert!(rendered.ends_with("#EXT-X-DISCONTINUITY\n#EXTINF:3.000000000,\n1.ts\n#EXT-X-ENDLIST\n"));
        assert!(parse("").is_err());
        assert!(parse("#EXTINF:2,\n#EXT-X-ENDLIST").is_err());
    }

    #[test]
    fn render_only_owned_paths_and_preserve_segment_times() {
        let base = Url::parse("https://cdn.example/a/").unwrap();
        let text = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:17\n#EXT-X-TARGETDURATION:3\n#EXTINF:2.25,remote text\nhttps://b.example/0.ts?k=hidden\n#EXT-X-DISCONTINUITY\n#EXTINF:1.75,\n1.ts\n#EXT-X-ENDLIST";
        let list = playlist(&base, &lines(text).unwrap(), false).unwrap();
        assert_eq!(list.seconds, 4.0);
        assert_eq!(list.segment_at(2.25), 1);
        let rendered = String::from_utf8(list.render().to_vec()).unwrap();
        assert!(rendered.contains("#EXT-X-MEDIA-SEQUENCE:17\n"));
        assert!(rendered.contains("0.ts\n#EXT-X-DISCONTINUITY\n#EXTINF:1.750000000,\n1.ts\n"));
        assert!(!rendered.contains("hidden"));
        for tag in [
            "#EXT-X-KEY:METHOD=AES-128,URI=\"x.key\"",
            "#EXT-X-MAP:URI=\"f.mp4\"",
            "#EXT-X-BYTERANGE:42@0",
            "#EXT-X-KEY:METHOD=NONE,URI=\"x\"",
        ] {
            let fake = text.replace("#EXT-X-DISCONTINUITY", tag);
            assert!(
                playlist(&base, &lines(&fake).unwrap(), false).is_err(),
                "{tag}"
            );
        }
    }
}
