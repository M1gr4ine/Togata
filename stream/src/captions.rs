use std::collections::BTreeSet;
use std::fmt::Write;

use anyhow::{Result, anyhow, ensure};
use bytes::Bytes;
use url::Url;

use crate::hls::{self, Asset};
use crate::net::Origin;
use crate::protection::Plan;

const MAX: usize = 2 * 1024 * 1024;
const PTS_WRAP: i64 = 1_i64 << 33;

fn invalid() -> anyhow::Error {
    anyhow!("WebVTT 字幕格式或时间轴不受支持。")
}

pub fn unsafe_character(character: char) -> bool {
    character.is_control()
        || matches!(character,
        '\u{00ad}' | '\u{061c}' | '\u{06dd}' | '\u{070f}' | '\u{17b4}'..='\u{17b5}' |
        '\u{180e}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' |
        '\u{feff}' | '\u{fff9}'..='\u{fffb}' | '\u{1bca0}'..='\u{1bca3}' | '\u{1d173}'..='\u{1d17a}' |
        '\u{e0001}' | '\u{e0020}'..='\u{e007f}')
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
struct Cue {
    from: i64,
    to: i64,
    body: String,
}

pub async fn load(origin: &Origin, asset: &Asset, url: &Url, mode: &Plan) -> Result<Bytes> {
    let (url, text, length) = origin.text(url, mode, MAX).await?;
    let milliseconds = (asset.list.seconds * 1000.0).round() as i64;
    let pts = if asset.list.resets == 0 {
        asset.first_pts()
    } else {
        None
    };
    let mut cues = BTreeSet::new();
    if text.starts_with("#EXTM3U") {
        ensure!(length <= 256 * 1024 && asset.list.resets == 0, invalid());
        let list = hls::playlist(&url, &hls::lines(&text)?, true)?;
        ensure!(
            list.resets == 0
                && (list.seconds - asset.list.seconds).abs()
                    <= (asset.list.seconds * 0.01).clamp(2.0, 10.0),
            invalid()
        );
        let mut remaining = MAX - length;
        for (i, part) in list.parts.iter().enumerate() {
            let (_, text, bytes) = origin.text(&part.url, mode, remaining).await?;
            remaining -= bytes;
            let from = (part.start * 1000.0).round() as i64;
            let to = list
                .parts
                .get(i + 1)
                .map_or(milliseconds, |next| (next.start * 1000.0).round() as i64);
            parse(&text, &mut cues, pts, milliseconds, from, to, true)?;
        }
    } else {
        parse(&text, &mut cues, pts, milliseconds, 0, milliseconds, false)?;
    }
    ensure!(!cues.is_empty(), invalid());
    let mut result = String::from("WEBVTT\n\n");
    for cue in cues {
        writeln!(
            result,
            "{} --> {}\n{}\n",
            stamp(cue.from),
            stamp(cue.to),
            cue.body
        )
        .unwrap();
        ensure!(result.len() <= MAX, invalid());
    }
    Ok(Bytes::from(result))
}

fn stamp(value: i64) -> String {
    format!(
        "{:02}:{:02}:{:02}.{:03}",
        value / 3_600_000,
        value / 60_000 % 60,
        value / 1000 % 60,
        value % 1000
    )
}

fn number(text: &str, digits: usize) -> Option<i64> {
    if text.len() != digits || !text.bytes().all(|value| value.is_ascii_digit()) {
        return None;
    }
    text.parse().ok()
}

fn milliseconds(value: &str) -> Option<i64> {
    let (clock, frac) = value.split_once('.')?;
    let mut pieces = clock.rsplit(':');
    let seconds = number(pieces.next()?, 2)?;
    let minutes = number(pieces.next()?, 2)?;
    let hours = if let Some(hour) = pieces.next() {
        if !(2..=3).contains(&hour.len()) {
            return None;
        }
        number(hour, hour.len())?
    } else {
        0
    };
    if pieces.next().is_some() || seconds >= 60 || minutes >= 60 {
        return None;
    }
    Some(((hours * 60 + minutes) * 60 + seconds) * 1000 + number(frac, 3)?)
}

fn timestamp_map(value: &str) -> Option<i64> {
    let mut local = None;
    let mut mpeg = None;
    for field in value.split(',') {
        if let Some(value) = field.strip_prefix("LOCAL:") {
            if local.replace(milliseconds(value)?).is_some() {
                return None;
            }
        } else {
            let value = field.strip_prefix("MPEGTS:")?;
            let ticks = number(value, value.len())?;
            if ticks >= PTS_WRAP || mpeg.replace(ticks).is_some() {
                return None;
            }
        }
    }
    Some(mpeg? - local? * 90)
}

fn plain(text: &str) -> String {
    let mut expanded = String::new();
    let mut tail = text;
    while let Some(at) = tail.find('&') {
        expanded.push_str(&tail[..at]);
        tail = &tail[at + 1..];
        let entity = tail.find(';').filter(|end| *end <= 32).and_then(|end| {
            let name = &tail[..end];
            let (first, second) = if let Some(code) = name.strip_prefix('#') {
                let value = if let Some(hex) = code.strip_prefix(['x', 'X']) {
                    u32::from_str_radix(hex, 16).ok()?
                } else {
                    code.parse().ok()?
                };
                (value, 0)
            } else {
                *web_atoms::NAMED_ENTITIES.get(&tail[..=end])?
            };
            Some((
                end,
                char::from_u32(first)?,
                char::from_u32(second).filter(|_| second != 0),
            ))
        });
        if let Some((end, character, second)) = entity {
            expanded.push(character);
            if let Some(character) = second {
                expanded.push(character);
            }
            tail = &tail[end + 1..];
        } else {
            expanded.push('&');
        }
    }
    expanded.push_str(tail);
    let mut plain = String::new();
    let mut rest = expanded.as_str();
    while let Some(character) = rest.chars().next() {
        if let Some((_, end)) = (character == '<').then(|| rest.split_once('>')).flatten() {
            rest = end;
            continue;
        }
        if let Some((_, end)) = rest.strip_prefix("{\\").and_then(|tag| tag.split_once('}')) {
            rest = end;
            continue;
        }
        plain.push(match character {
            '<' => '＜',
            '>' => '＞',
            '{' => '｛',
            '}' => '｝',
            '\\' => '＼',
            '&' => '＆',
            c if unsafe_character(c) => ' ',
            c => c,
        });
        rest = &rest[character.len_utf8()..];
    }
    plain.trim().to_owned()
}

fn parse(
    text: &str,
    cues: &mut BTreeSet<Cue>,
    pts: Option<i64>,
    duration: i64,
    begin: i64,
    end: i64,
    segmented: bool,
) -> Result<()> {
    ensure!(
        !text.contains('\0') && text.bytes().filter(|&byte| byte == b'\n').count() <= 60_000,
        invalid()
    );
    let normalized = text.replace("\r\n", "\n").replace('\r', "\n");
    let lines = normalized.split('\n').map(str::trim).collect::<Vec<_>>();
    ensure!(
        lines.iter().all(|line| line.len() <= 4096)
            && lines[0]
                .strip_prefix("WEBVTT")
                .is_some_and(|rest| rest.is_empty() || rest.starts_with([' ', '\t'])),
        invalid()
    );
    let start = lines[1..]
        .iter()
        .position(|line| line.is_empty())
        .map_or(lines.len(), |at| at + 1);
    let mut map = None;
    for line in &lines[1..start] {
        let value = line
            .strip_prefix("X-TIMESTAMP-MAP=")
            .and_then(timestamp_map)
            .ok_or_else(invalid)?;
        ensure!(map.replace(value).is_none(), invalid());
    }
    let transport = segmented || map.is_some();
    let offset = if transport {
        map.unwrap_or(0) - pts.ok_or_else(invalid)?
    } else {
        0
    };
    for block in lines[start..]
        .split(|line| line.is_empty())
        .filter(|block| !block.is_empty())
    {
        let first = block[0];
        if matches!(first, "NOTE" | "STYLE" | "REGION")
            || first
                .strip_prefix("NOTE")
                .is_some_and(|tail| tail.starts_with([' ', '\t']))
        {
            continue;
        }
        let at = usize::from(!first.contains("-->"));
        ensure!(block.len() > at + 1, invalid());
        let mut timing = block[at].split_ascii_whitespace();
        let local = timing.next().and_then(milliseconds).ok_or_else(invalid)?;
        ensure!(timing.next() == Some("-->"), invalid());
        let length = timing.next().and_then(milliseconds).ok_or_else(invalid)? - local;
        ensure!(length > 0 && length <= duration + 1000, invalid());
        let mut ticks = local * 90 + offset;
        if transport {
            let anchor = if end - begin > PTS_WRAP / 180 {
                local
            } else {
                begin
            };
            let epochs = ((ticks - anchor * 90) as f64 / PTS_WRAP as f64).round() as i64;
            ticks -= epochs * PTS_WRAP;
        }
        let from = (ticks as f64 / 90.0).round() as i64;
        let to = from + length;
        ensure!(
            from < end + 100 && to > begin - 100 && from >= -1000 && to <= duration + 1000,
            invalid()
        );
        if to <= 0 || from >= duration {
            continue;
        }
        let body = block[at + 1..]
            .iter()
            .map(|line| plain(line))
            .filter(|line| !line.is_empty())
            .collect::<Vec<_>>()
            .join("\n");
        ensure!(body.len() <= 4096, invalid());
        if !body.is_empty() {
            cues.insert(Cue {
                from: from.max(0),
                to: to.min(duration),
                body,
            });
        }
        ensure!(cues.len() <= 20_000, invalid());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_wraparound_and_sanitizes_repeated_cues() {
        let source = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:45000\n\ncue id\n00:00:00.000 --> 00:00:02.000 position:1%\n&lt;b&gt;简体字幕&lt;/b&gt; &#123;\\an8&#125;Test\n";
        let mut cues = BTreeSet::new();
        for _ in 0..2 {
            parse(
                source,
                &mut cues,
                Some(PTS_WRAP - 45_000),
                10_000,
                0,
                5000,
                true,
            )
            .unwrap();
        }
        let cue = cues.first().unwrap();
        assert_eq!(cues.len(), 1);
        assert_eq!(
            (cue.from, cue.to, cue.body.as_str()),
            (1000, 3000, "简体字幕 Test")
        );
        assert!(parse(source, &mut cues, None, 10000, 0, 5000, true).is_err());
    }
}
