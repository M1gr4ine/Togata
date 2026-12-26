//! Only paths from a previously validated torrent can be appended to a
//! BEP 19 directory. Local filesystem names are never used as URL components.
use super::http;
use crate::manifest::{self, Dictionary, Entry, Video, dictionary, text};
use librqbit::ByteBuf;
use librqbit_bencode::dyn_from_bytes;
use std::sync::Arc;
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
use url::Url;

pub(super) struct Source {
    pub routes: http::Routes,
    pub url: Url,
    pub base: Option<Url>,
    pub slots: Arc<Semaphore>,
    pub rejected: CancellationToken,
}

pub(super) struct File {
    pub start: u64,
    pub size: u64,
    pub padding: bool,
    path: Vec<String>,
}

impl File {
    pub fn url(&self, base: &Url) -> Option<Url> {
        let mut url = base.clone();
        url.path_segments_mut()
            .ok()?
            .pop_if_empty()
            .extend(&self.path);
        (url.as_str().len() <= http::MAX_URL).then_some(url)
    }
}

pub(super) struct Layout {
    files: Vec<File>,
    selected: usize,
    piece: u64,
    multi: bool,
}

pub(super) struct Span<'a> {
    pub file: &'a File,
    pub start: u64,
    pub len: usize,
}

impl Layout {
    pub fn video(&self) -> &File {
        &self.files[self.selected]
    }

    pub fn spans(&self, offset: i64, len: usize, whole_piece: bool) -> Option<Vec<Span<'_>>> {
        let video = self.video();
        let start = video.start.checked_add_signed(offset)?;
        let end = start.checked_add(len as u64)?;
        let video_end = video.start + video.size;
        if len == 0 || len > 64 << 20 || start >= video_end || end <= video.start {
            return None;
        }
        if whole_piece {
            let last = self.files.last()?;
            let total = last.start + last.size;
            if !start.is_multiple_of(self.piece) || end != (start + self.piece).min(total) {
                return None;
            }
        }
        if start >= video.start && end <= video_end {
            return Some(vec![Span {
                file: video,
                start: start - video.start,
                len,
            }]);
        }
        // Only a complete, aligned v1 boundary piece may include adjacent
        // files. Never turn this into a general-purpose sibling file reader.
        if !whole_piece {
            return None;
        }
        let mut parts = Vec::new();
        for file in &self.files {
            let left = start.max(file.start);
            let right = end.min(file.start + file.size);
            if left < right {
                // Bound request amplification from thousands of tiny entries.
                if parts.len() == 32 {
                    return None;
                }
                parts.push(Span {
                    file,
                    start: left - file.start,
                    len: (right - left) as usize,
                });
            }
        }
        Some(parts)
    }
}

fn length(dict: &Dictionary<'_>) -> Option<u64> {
    let Entry::Integer(n) = dict.get(&ByteBuf(b"length"))? else {
        return None;
    };
    u64::try_from(*n).ok()
}

// V2's video.index is always zero. Reproduce the bytewise tree order and
// compare the selected file's global first piece and authenticated root.
fn find_v2(
    tree: &Dictionary<'_>,
    video: &Video,
    first: &mut u64,
    path: &mut Vec<String>,
) -> Option<()> {
    let layout = video.v2.as_ref()?;
    let mut children: Vec<_> = tree.iter().collect();
    children.sort_unstable_by_key(|(key, _)| key.0);
    for (key, entry) in children {
        let node = dictionary(entry).ok()?;
        if key.0.is_empty() {
            let size = length(node)?;
            if *first == u64::from(layout.first)
                && size == video.bytes
                && matches!(node.get(&ByteBuf(b"pieces root")), Some(Entry::Bytes(hash)) if hash.0 == layout.root)
            {
                return Some(());
            }
            *first += size.div_ceil(u64::from(video.piece));
        } else {
            path.push(std::str::from_utf8(key.0).ok()?.to_owned());
            if find_v2(node, video, first, path).is_some() {
                return Some(());
            }
            path.pop();
        }
    }
    None
}

fn layout(info: &Dictionary<'_>, video: &Video) -> Option<Layout> {
    let name = text(info.get(&ByteBuf(b"name"))?).ok()?;
    let mut files = Vec::new();
    let mut multi = false;
    if let Some(tree) = info.get(&ByteBuf(b"file tree")) {
        let tree = dictionary(tree).ok()?;
        let mut path = Vec::new();
        find_v2(tree, video, &mut 0, &mut path)?;
        multi = tree.len() > 1 || path.len() > 1 || info.contains_key(&ByteBuf(b"files"));
        if multi {
            path.insert(0, name.to_owned());
        }
        files.push(File {
            start: 0,
            size: video.bytes,
            padding: false,
            path,
        });
    } else if let Some(Entry::List(entries)) = info.get(&ByteBuf(b"files")) {
        multi = true;
        let mut start = 0;
        for entry in entries {
            let file = dictionary(entry).ok()?;
            let size = length(file)?;
            let Entry::List(parts) = file.get(&ByteBuf(b"path"))? else {
                return None;
            };
            let mut path = vec![name.to_owned()];
            for part in parts {
                path.push(text(part).ok()?.to_owned());
            }
            let padding = file
                .get(&ByteBuf(b"attr"))
                .is_some_and(|v| matches!(v, Entry::Bytes(bytes) if bytes.0.contains(&b'p')));
            files.push(File {
                start,
                size,
                padding,
                path,
            });
            start = start.checked_add(size)?;
        }
    } else {
        files.push(File {
            start: 0,
            size: length(info)?,
            padding: false,
            path: vec![name.to_owned()],
        });
    }
    let file = files.get(video.index)?;
    if file.size != video.bytes || file.padding || file.path.last()? != &video.name {
        return None;
    }
    Some(Layout {
        files,
        selected: video.index,
        piece: video.piece.into(),
        multi,
    })
}

#[derive(Clone, Copy)]
enum Kind {
    Mirror,
    WebSeed,
    Alternate,
}

pub(super) fn parse(
    raw: &[u8],
    input: &str,
    video: &Video,
    extra: &[String],
) -> Option<(Layout, Vec<Source>)> {
    if raw.len() > manifest::MAX_METADATA || video.piece == 0 {
        return None;
    }
    let value = dyn_from_bytes::<ByteBuf>(raw).ok()?;
    let top = dictionary(&value).ok()?;
    let layout = layout(dictionary(top.get(&ByteBuf(b"info"))?).ok()?, video)?;
    let mut sources: Vec<Source> = Vec::new();
    let mut add = |raw: &str, kind: Kind| -> Option<()> {
        if sources.len() >= 16 {
            return None;
        }
        let url = http::checked(raw)?;
        let directory = url.path().ends_with('/');
        if directory && matches!(kind, Kind::Mirror) {
            return None;
        }
        let (url, base) = if directory || (layout.multi && matches!(kind, Kind::WebSeed)) {
            (layout.video().url(&url)?, Some(url))
        } else {
            (url, None)
        };
        if let Some(existing) = sources.iter_mut().find(|s| s.url == url) {
            if base.is_some() {
                existing.base = base;
            }
            return None;
        }
        let slots = sources
            .iter()
            .find(|s| s.url.origin() == url.origin())
            .map(|s| s.slots.clone())
            .unwrap_or_else(|| Arc::new(Semaphore::new(4)));
        sources.push(Source {
            routes: http::Routes::default(),
            url,
            base,
            slots,
            rejected: CancellationToken::new(),
        });
        Some(())
    };
    for mirror in extra.iter().take(8) {
        add(mirror, Kind::Mirror);
    }
    if input.len() <= 8192
        && input
            .get(..7)
            .is_some_and(|p| p.eq_ignore_ascii_case("magnet:"))
        && let Ok(uri) = Url::parse(input)
    {
        for (key, value) in uri.query_pairs() {
            if key.eq_ignore_ascii_case("ws") {
                add(&value, Kind::WebSeed);
            } else if key.eq_ignore_ascii_case("as") {
                add(&value, Kind::Alternate);
            }
        }
    }
    if let Some(list) = top.get(&ByteBuf(b"url-list")) {
        let entries = match list {
            Entry::List(values) => values.as_slice(),
            other => std::slice::from_ref(other),
        };
        for item in entries.iter().take(64) {
            if let Ok(raw) = text(item) {
                add(raw, Kind::WebSeed);
            }
        }
    }
    (!sources.is_empty()).then_some((layout, sources))
}
