use std::fmt::Write as _;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};

use super::{Kind, Resource};

pub(super) const LIMIT: usize = 2 * 1024 * 1024;
pub(super) const INVALID: &str = "不支持或无效的 HLS 播放清单。";

const FLAGS: &[&str] = &[
    "#EXT-X-ENDLIST",
    "#EXT-X-DISCONTINUITY",
    "#EXT-X-INDEPENDENT-SEGMENTS",
    "#EXT-X-I-FRAMES-ONLY",
    "#EXT-X-GAP",
];
const SCALARS: &[&str] = &[
    "#EXT-X-VERSION",
    "#EXT-X-TARGETDURATION",
    "#EXT-X-MEDIA-SEQUENCE",
    "#EXT-X-DISCONTINUITY-SEQUENCE",
    "#EXT-X-PLAYLIST-TYPE",
    "#EXT-X-ALLOW-CACHE",
    "#EXT-X-BYTERANGE",
    "#EXT-X-PROGRAM-DATE-TIME",
    "#EXT-X-BITRATE",
];
const VARIANT: &[&str] = &[
    "BANDWIDTH",
    "AVERAGE-BANDWIDTH",
    "CODECS",
    "RESOLUTION",
    "FRAME-RATE",
    "HDCP-LEVEL",
    "VIDEO-RANGE",
    "AUDIO",
    "VIDEO",
    "SUBTITLES",
    "CLOSED-CAPTIONS",
    "SCORE",
];

pub(super) fn rewrite(
    body: &[u8],
    vod_only: bool,
    mut local: impl FnMut(&str, Kind, Option<Duration>) -> Result<String>,
) -> Result<(String, bool)> {
    let text = std::str::from_utf8(body)?;
    let mut lines = text.strip_prefix('\u{feff}').unwrap_or(text).lines();
    ensure!(lines.next() == Some("#EXTM3U"), INVALID);
    let mut output = String::from("#EXTM3U\n");
    let mut variant = false;
    let mut media = false;
    let mut ended = false;
    let mut regular = true;
    let mut duration = None;
    let mut byterange = false;
    for (index, raw) in lines.enumerate() {
        ensure!(index < 19999, INVALID);
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') && !line.starts_with("#EXT") {
            continue;
        }
        ensure!(
            line.len() <= 8192
                && !line.chars().any(char::is_control)
                && !line.contains("{$")
                && !line.contains('\\'),
            INVALID
        );
        if !line.starts_with('#') {
            media |= !variant;
            let kind = if variant {
                Kind::Playlist
            } else {
                Kind::Segment
            };
            let seconds = duration.take().filter(|_| !byterange && !variant);
            writeln!(output, "{}", local(line, kind, seconds)?)?;
            variant = false;
            byterange = false;
        } else {
            ensure!(!variant, INVALID);
            let (tag, value) = line
                .split_once(':')
                .map_or((line, None), |(tag, value)| (tag, Some(value)));
            byterange |= tag == "#EXT-X-BYTERANGE";
            regular &= !matches!(
                tag,
                "#EXT-X-BYTERANGE"
                    | "#EXT-X-I-FRAMES-ONLY"
                    | "#EXT-X-GAP"
                    | "#EXT-X-MAP"
                    | "#EXT-X-DISCONTINUITY"
                    | "#EXT-X-KEY"
                    | "#EXT-X-SESSION-KEY"
            );
            let Some(value) = value else {
                ensure!(FLAGS.contains(&tag), INVALID);
                ended |= tag == "#EXT-X-ENDLIST";
                writeln!(output, "{tag}")?;
                continue;
            };
            if SCALARS.contains(&tag) {
                ensure!(
                    !value.is_empty()
                        && value.bytes().all(|b| b.is_ascii_digit()
                            || b.is_ascii_uppercase()
                            || b"TtZz:.+@-".contains(&b)),
                    INVALID
                );
                writeln!(output, "{line}")?;
            } else if tag == "#EXTINF" {
                let (seconds, _) = value.split_once(',').context(INVALID)?;
                let valid = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit());
                ensure!(
                    seconds
                        .split_once('.')
                        .map_or_else(|| valid(seconds), |(a, b)| valid(a) && valid(b)),
                    INVALID
                );
                duration = Duration::try_from_secs_f64(seconds.parse()?)
                    .ok()
                    .filter(|duration| !duration.is_zero());
                writeln!(output, "#EXTINF:{seconds},")?;
            } else {
                variant = tag == "#EXT-X-STREAM-INF";
                regular &= !variant;
                write_attributes(&mut output, tag, value, &mut local)?;
            }
        }
        ensure!(output.len() <= LIMIT, INVALID);
    }
    // A live DVR window can report a nonzero duration. Only a closed media
    // playlist is eligible for a movie measurement; master lists have no end tag.
    ensure!(!vod_only || !media || ended, "无法用直播清单核验影片时长。");
    ensure!(!variant && output.len() <= LIMIT, INVALID);
    Ok((output, media && ended && regular))
}

// This provider splices the same clear clip at changing positions and at EOF.
// The movie's implicit sequence numbers exclude those inserts. Never renumber
// unrelated HLS streams just because they have discontinuities or short clips.
pub(super) fn continuous_movie<'a>(
    playlist: &str,
    base: &url::Url,
    resource: impl Fn(&str) -> Option<&'a Resource>,
) -> Option<String> {
    const BREAK: &str = "\n#EXT-X-DISCONTINUITY\n";
    let host = base.host_str()?;
    if host != "vod.guoluche.com" {
        return None;
    }
    let body = playlist.strip_suffix("\n#EXT-X-ENDLIST\n")?;
    let (first, rest) = body.split_once(BREAK)?;
    let (insert, rest) = rest.split_once(BREAK)?;
    let (header, start) = first.split_once("\n#EXT-X-KEY:")?;
    if !header.lines().any(|l| l == "#EXT-X-PLAYLIST-TYPE:VOD")
        || !header.lines().any(|l| l == "#EXT-X-MEDIA-SEQUENCE:0")
        || !header.lines().all(|l| {
            matches!(
                l,
                "#EXTM3U" | "#EXT-X-PLAYLIST-TYPE:VOD" | "#EXT-X-MEDIA-SEQUENCE:0"
            ) || l.starts_with("#EXT-X-TARGETDURATION:")
                || l.starts_with("#EXT-X-VERSION:")
        })
    {
        return None;
    }
    let (key, opening) = start.split_once('\n')?;
    // Attribute names are sorted and all references are local at this point.
    let key_name = key
        .strip_prefix("METHOD=AES-128,URI=\"")?
        .strip_suffix('"')?;
    if resource(key_name)?.url.host_str()? != host {
        return None;
    }
    let segments = |text: &str, expected_host: &str| {
        let mut lines = text.lines();
        let mut length = Duration::ZERO;
        while let Some(info) = lines.next() {
            info.strip_prefix("#EXTINF:")?;
            let link = lines.next()?;
            let part = resource(link)?;
            if !link.ends_with(".ts") || part.url.host_str()? != expected_host {
                return None;
            }
            length = length.checked_add(part.duration?)?;
        }
        (!length.is_zero()).then_some(length)
    };
    segments(opening, host)?;
    let clip = insert.strip_prefix("#EXT-X-KEY:METHOD=NONE\n")?;
    if segments(clip, "vod.360zyx.vip")? > Duration::from_secs(30) {
        return None;
    }
    let mut result = first.to_owned();
    let mut groups = rest.split(BREAK);
    while let Some(group) = groups.next() {
        let (next_key, parts) = group.strip_prefix("#EXT-X-KEY:")?.split_once('\n')?;
        if next_key != key || groups.next()? != insert {
            return None;
        }
        segments(parts, host)?;
        result.push('\n');
        result.push_str(parts);
    }
    result.push_str("\n#EXT-X-ENDLIST\n");
    Some(result)
}

fn write_attributes(
    out: &mut String,
    tag: &str,
    input: &str,
    local: &mut impl FnMut(&str, Kind, Option<Duration>) -> Result<String>,
) -> Result<()> {
    let mut fields = crate::hls::attributes(input)?;
    let allowed: &[&str] = match tag {
        "#EXT-X-STREAM-INF" | "#EXT-X-I-FRAME-STREAM-INF" => {
            // Older masters still carry PROGRAM-ID. It is not needed for rendition selection.
            if let Some(id) = fields.remove("PROGRAM-ID") {
                ensure!(
                    id.bytes().all(|b| b.is_ascii_digit()) && id.parse::<u64>().is_ok(),
                    INVALID
                );
            }
            VARIANT
        }
        "#EXT-X-MEDIA" => &[
            "TYPE",
            "GROUP-ID",
            "LANGUAGE",
            "ASSOC-LANGUAGE",
            "NAME",
            "DEFAULT",
            "AUTOSELECT",
            "FORCED",
            "INSTREAM-ID",
            "CHARACTERISTICS",
            "CHANNELS",
        ],
        "#EXT-X-MAP" => &["BYTERANGE"],
        "#EXT-X-KEY" | "#EXT-X-SESSION-KEY" => &["METHOD", "IV", "KEYFORMAT", "KEYFORMATVERSIONS"],
        "#EXT-X-START" => &["TIME-OFFSET", "PRECISE"],
        _ => return Err(anyhow!(INVALID)),
    };
    let reference_kind = match tag {
        "#EXT-X-KEY" | "#EXT-X-SESSION-KEY" => Some(Kind::Key),
        "#EXT-X-MAP" => Some(Kind::Segment),
        "#EXT-X-MEDIA" | "#EXT-X-I-FRAME-STREAM-INF" => Some(Kind::Playlist),
        _ => None,
    };
    let uri = fields.get("URI");
    if reference_kind == Some(Kind::Key) {
        if tag == "#EXT-X-KEY" && fields.len() == 1 && fields.get("METHOD") == Some(&"NONE") {
            out.push_str("#EXT-X-KEY:METHOD=NONE\n");
            return Ok(());
        }
        ensure!(
            fields.get("METHOD") == Some(&"AES-128")
                && fields
                    .get("KEYFORMAT")
                    .is_none_or(|value| *value == "\"identity\""),
            INVALID
        );
    }
    ensure!(
        !fields.is_empty()
            && (!matches!(
                tag,
                "#EXT-X-KEY" | "#EXT-X-SESSION-KEY" | "#EXT-X-MAP" | "#EXT-X-I-FRAME-STREAM-INF"
            ) || uri.is_some()),
        INVALID
    );
    let mut items: Vec<_> = fields.into_iter().collect();
    items.sort_unstable_by_key(|(key, _)| *key);
    write!(out, "{tag}:")?;
    for (index, (key, value)) in items.into_iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        if key == "URI" {
            let reference = value
                .strip_prefix('"')
                .and_then(|value| value.strip_suffix('"'))
                .context(INVALID)?;
            write!(
                out,
                "URI=\"{}\"",
                local(reference, reference_kind.context(INVALID)?, None)?
            )?;
        } else {
            ensure!(
                allowed.contains(&key)
                    && !value.contains("://")
                    && !value.starts_with("\"//")
                    && (value.starts_with('"')
                        || !value.chars().any(|c| c == '"' || c.is_whitespace())),
                INVALID
            );
            write!(out, "{key}={value}")?;
        }
    }
    out.push('\n');
    Ok(())
}
