use std::fmt::Write as _;
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};

use super::Kind;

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

// A repeated clip alone may be part of the movie. Only use this candidate if
// a second snapshot has identical movie segments but different splice points.
pub(super) struct Splices {
    pub movie: String,
    positions: Vec<usize>,
    clip: Vec<Duration>,
}

impl Splices {
    pub fn moved(&self, other: &Self) -> bool {
        // Campaign URLs can rotate between downloads. Within each snapshot the
        // entire clip must repeat verbatim, including the copy at the end.
        self.movie == other.movie
            && self.clip == other.clip
            && self.positions.len() == other.positions.len()
            && self.positions != other.positions
    }
}

pub(super) fn splices(body: &[u8], base: &url::Url) -> Result<Option<Splices>> {
    let text = std::str::from_utf8(body)?;
    if !text.contains("#EXT-X-KEY:METHOD=NONE") || !text.contains("#EXT-X-DISCONTINUITY") {
        return Ok(None);
    }
    // Validate even the references that a successful comparison would omit.
    let mut simple = true;
    let (playlist, _) = rewrite(body, false, |reference, kind, duration| {
        let url = crate::net::resolve_mobile(reference, Some(base))?;
        simple &= match kind {
            Kind::Key => true,
            Kind::Segment => duration.is_some() && url.path().ends_with(".ts"),
            _ => false,
        };
        Ok(reference.to_owned())
    })?;
    Ok(if simple { split_movie(&playlist) } else { None })
}

fn split_movie(playlist: &str) -> Option<Splices> {
    const BREAK: &str = "\n#EXT-X-DISCONTINUITY\n";
    let body = playlist.strip_suffix("\n#EXT-X-ENDLIST\n")?;
    let (first, rest) = body.split_once(BREAK)?;
    let (insert, rest) = rest.split_once(BREAK)?;
    let (header, _) = first.split_once("\n#EXTINF:")?;
    let opening = &first[header.len() + 1..];
    let (header, key) = match header.split_once("\n#EXT-X-KEY:") {
        Some((header, key)) if key.starts_with("METHOD=AES-128,URI=\"") && key.ends_with('"') => {
            (header, format!("#EXT-X-KEY:{key}\n"))
        }
        Some(_) => return None,
        None => (header, String::new()),
    };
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
    let segments = |text: &str, mut clip: Option<&mut Vec<Duration>>| {
        let mut lines = text.lines();
        let mut length = Duration::ZERO;
        while let Some(info) = lines.next() {
            let seconds = info
                .strip_prefix("#EXTINF:")?
                .strip_suffix(',')?
                .parse()
                .ok()?;
            let duration = Duration::try_from_secs_f64(seconds).ok()?;
            length = length.checked_add(duration)?;
            if let Some(parts) = &mut clip {
                parts.push(duration);
            }
            if lines.next()?.starts_with('#') {
                return None;
            }
        }
        (!length.is_zero()).then_some(length)
    };
    segments(opening, None)?;
    let mut clip = Vec::new();
    if segments(
        insert.strip_prefix("#EXT-X-KEY:METHOD=NONE\n")?,
        Some(&mut clip),
    )? > Duration::from_secs(30)
    {
        return None;
    }
    let mut movie = first.to_owned();
    let mut positions = vec![movie.len()];
    let mut groups = rest.split(BREAK);
    while let Some(group) = groups.next() {
        let parts = group.strip_prefix(&key)?;
        if groups.next()? != insert {
            return None;
        }
        segments(parts, None)?;
        movie.push('\n');
        movie.push_str(parts);
        positions.push(movie.len());
    }
    movie.push_str("\n#EXT-X-ENDLIST\n");
    Some(Splices {
        movie,
        positions,
        clip,
    })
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
        "#EXT-X-MEDIA" if fields.get("TYPE") == Some(&"SUBTITLES") => Some(Kind::Auxiliary),
        "#EXT-X-I-FRAME-STREAM-INF" => Some(Kind::Auxiliary),
        "#EXT-X-MEDIA" => Some(Kind::Playlist),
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
