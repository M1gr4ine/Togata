use crate::{TRACKERS, v2};
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, ByteBuf, Magnet, Session, dht::Id20,
    torrent_from_bytes_ext,
};
use librqbit_bencode::{BencodeValue, dyn_from_bytes};
use regex::Regex;
use std::{
    collections::HashSet,
    net::SocketAddr,
    path::Path,
    sync::{Arc, LazyLock},
};
use tokio::io::AsyncReadExt;

pub(crate) const MAX_METADATA: usize = 8 << 20;
pub const MAX_PREFETCHED_METADATA: usize = 2 << 20;
const EXTRAS: &[&str] = &[
    "sample",
    "samples",
    "trailer",
    "trailers",
    "extra",
    "extras",
    "featurettes",
    "预告",
    "預告",
    "花絮",
    "样片",
    "樣片",
];
static DEVICE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]|CONIN\$|CONOUT\$)([.]|$)").unwrap()
});
static BAD_SUFFIX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\.(exe|scr|dll|sys|drv|ocx|cpl|pif|msi|msp|msix|appx|bat|cmd|ps1|psm1|psd1|vbs|vbe|js|jse|wsf|wsh|hta|lnk|sh|py|jar|reg|apk|iso|torrent)(\.|$)").unwrap()
});
static DOUBLE_SUFFIX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\.(com|url|zip|rar|7z|tar|gz|dmg|img|cab|html|docm|xlsm)$").unwrap()
});
static WEB_DOMAIN: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)(^|[.\s])www\.[a-z0-9-]+\.com$").unwrap());
static EXCERPT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)(^|[. _\-\[(])(sample|trailer|teaser|preview|featurette|样片|樣片|预告|預告|花絮)[\])]?$").unwrap()
});

// Never use the 20-byte wire prefix as the cache key for a v2 magnet.
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum Identity {
    V1(Id20),
    V2 { hash: v2::Hash, v1: Option<Id20> },
}

impl Identity {
    pub fn wire(self) -> Id20 {
        match self {
            Self::V1(id) => id,
            Self::V2 { hash, .. } => Id20::new(hash[..20].try_into().unwrap()),
        }
    }

    pub fn matches(self, info: &[u8]) -> bool {
        match self {
            Self::V1(id) => v2::sha1(info) == id.0,
            Self::V2 { hash, v1 } => {
                v2::sha256(info) == hash && v1.is_none_or(|id| v2::sha1(info) == id.0)
            }
        }
    }
}

pub struct MagnetInput {
    pub id: Identity,
    pub trackers: Vec<String>,
}

impl MagnetInput {
    pub fn address(&self) -> String {
        // librqbit 8 reads AddTorrentOptions.trackers only for torrent bytes.
        // A magnet must carry the approved trackers in its own query.
        Magnet::from_id20(self.id.wire(), self.trackers.clone(), None).to_string()
    }

    pub fn parse(input: &str, directory: bool) -> Result<Option<Self>> {
        if !input
            .get(..7)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("magnet:"))
        {
            return Ok(None);
        }
        ensure!(input.len() <= 8192, "磁力链接太长");
        let url = url::Url::parse(input).context("磁力链接格式不正确")?;
        let mut hash = None;
        let mut v2 = None;
        let mut trackers = Vec::new();
        for (key, value) in url.query_pairs() {
            if key.eq_ignore_ascii_case("xt")
                && let Some(id) = value.to_ascii_uppercase().strip_prefix("URN:BTIH:")
            {
                let parsed = id.parse::<Id20>().context("无效的磁力链接")?;
                ensure!(
                    hash.is_none_or(|old| old == parsed),
                    "磁力链接包含多个不同的 BT 标识"
                );
                hash = Some(parsed);
            }
            if key.eq_ignore_ascii_case("xt")
                && let Some(token) = value.to_ascii_uppercase().strip_prefix("URN:BTMH:")
            {
                let encoded = token.strip_prefix("1220").context("不支持的 V2 磁力标识")?;
                let mut parsed = [0; 32];
                hex::decode_to_slice(encoded, &mut parsed).context("无效的 V2 磁力标识")?;
                ensure!(
                    v2.is_none_or(|old| old == parsed),
                    "磁力链接包含多个不同的 V2 标识"
                );
                v2 = Some(parsed);
            }
            if key.eq_ignore_ascii_case("tr")
                && !directory
                && let Some(url) = TRACKERS.iter().find(|url| url.eq_ignore_ascii_case(&value))
                && !trackers.iter().any(|known| known == url)
            {
                trackers.push((*url).to_owned());
            }
        }
        if directory {
            trackers = TRACKERS.into_iter().map(str::to_owned).collect();
        }
        Ok(Some(Self {
            id: match v2 {
                Some(hash2) => Identity::V2 {
                    hash: hash2,
                    v1: hash,
                },
                None => Identity::V1(hash.context("缺少有效的 BT 磁力标识")?),
            },
            trackers,
        }))
    }
}

pub struct Video {
    pub index: usize,
    pub name: String,
    pub bytes: u64,
    pub extension: String,
    pub piece: u32,
    pub torrent: Vec<u8>,
    pub peers: Vec<SocketAddr>,
    pub v2: Option<v2::Layout>,
}

pub async fn fetch(
    session: &Arc<Session>,
    magnet: &MagnetInput,
    peers: Vec<SocketAddr>,
) -> Result<(Vec<u8>, Vec<SocketAddr>)> {
    ensure!(
        matches!(magnet.id, Identity::V1(_)),
        "V2 清单必须使用文件树传输"
    );
    let options = AddTorrentOptions {
        list_only: true,
        initial_peers: Some(peers),
        ..Default::default()
    };
    let AddTorrentResponse::ListOnly(list) = session
        .add_torrent(AddTorrent::from_url(magnet.address()), Some(options))
        .await?
    else {
        anyhow::bail!("未取得种子清单")
    };
    Ok((list.torrent_bytes.to_vec(), list.seen_peers))
}

#[derive(Debug)]
pub(crate) enum DirectoryReply {
    Data(String),
    Unavailable,
    Invalid,
}

pub(crate) type PendingDirectory = tokio::sync::oneshot::Receiver<DirectoryReply>;

// The catalog and BT both describe the same magnet. Whichever supplies
// bytes first still passes through validate_request, including its exact
// identity and selected-file checks. Only a network miss allows fallback.
pub(crate) async fn with_directory(
    pending: Option<PendingDirectory>,
    fetch: impl Future<Output = Result<(Vec<u8>, Vec<SocketAddr>)>>,
) -> Result<(Vec<u8>, Vec<SocketAddr>)> {
    use futures_util::FutureExt;
    let Some(reply) = pending else {
        return fetch.await;
    };
    let catalog = async {
        match tokio::time::timeout(std::time::Duration::from_secs(5), reply).await {
            Ok(Ok(DirectoryReply::Data(data))) => decode_prefetched(&data).map(Some),
            Ok(Ok(DirectoryReply::Invalid)) => anyhow::bail!("目录返回的 BT 清单格式异常"),
            _ => Ok(None),
        }
    };
    tokio::pin!(fetch, catalog);
    tokio::select! {
        biased;
        result = &mut catalog => match result? {
            Some(data) => {
                // If both complete together, retain the already discovered
                // suppliers without waiting for the peer metadata path.
                let seen = fetch.now_or_never().and_then(Result::ok)
                    .map(|(_, peers)| peers).unwrap_or_default();
                Ok((data, seen))
            }
            None => fetch.await,
        },
        result = &mut fetch => match result {
            Ok(meta) => Ok(meta),
            Err(error) => match catalog.await? {
                Some(data) => Ok((data, vec![])),
                None => Err(error),
            },
        },
    }
}

pub fn decode_prefetched(data: &str) -> Result<Vec<u8>> {
    ensure!(
        data.len() <= MAX_PREFETCHED_METADATA.div_ceil(3) * 4,
        "预取种子清单过大"
    );
    let bytes = STANDARD.decode(data).context("预取种子清单编码错误")?;
    ensure!(
        !bytes.is_empty() && bytes.len() <= MAX_PREFETCHED_METADATA,
        "预取种子清单为空或过大"
    );
    Ok(bytes)
}

pub async fn read_local(input: &str) -> Result<Vec<u8>> {
    let path = Path::new(input);
    ensure!(
        path.is_absolute()
            && !input.starts_with(r"\\")
            && !input.starts_with("//")
            && path
                .extension()
                .is_some_and(|s| s.eq_ignore_ascii_case("torrent")),
        "请选择本机 .torrent 文件或磁力链接"
    );
    let mut file = tokio::fs::File::open(path)
        .await
        .context("无法打开本机种子文件")?;
    let info = file.metadata().await?;
    ensure!(
        info.is_file() && (1..=MAX_METADATA as u64).contains(&info.len()),
        "本机种子清单为空或过大"
    );
    let mut bytes = Vec::with_capacity(info.len() as usize);
    (&mut file)
        .take((MAX_METADATA + 1) as u64)
        .read_to_end(&mut bytes)
        .await?;
    Ok(bytes)
}

#[cfg(test)]
pub fn validate(data: &[u8], expected: Option<Id20>, peers: Vec<SocketAddr>) -> Result<Video> {
    validate_request(data, expected.map(Identity::V1), peers, None)
}

pub fn validate_request(
    data: &[u8],
    expected: Option<Identity>,
    peers: Vec<SocketAddr>,
    episode_file: Option<&str>,
) -> Result<Video> {
    ensure!(
        data.first() == Some(&b'd') && data.len() <= MAX_METADATA,
        "种子清单大小或编码异常"
    );
    let (end, raw) = encoding_prefix(data, false)?;
    ensure!(end == data.len(), "种子清单末尾有多余内容");
    let raw = raw.context("种子缺少文件清单")?;
    ensure!(
        expected.is_none_or(|id| id.matches(raw)),
        "BT 清单与磁力链接不一致"
    );
    let value = dyn_from_bytes::<ByteBuf>(data).context("种子编码异常")?;
    let top = dictionary(&value)?;
    let fields = dictionary(top.get(&ByteBuf(b"info")).context("缺少清单")?)?;
    if fields.contains_key(&ByteBuf(b"file tree")) || fields.contains_key(&ByteBuf(b"meta version"))
    {
        encoding_prefix(raw, true)?;
        return v2::layout(top, fields, raw, expected, peers, episode_file);
    }
    ensure!(
        !matches!(expected, Some(Identity::V2 { .. })),
        "V2 磁力与种子版本不一致"
    );
    validate_other_paths(fields)?;
    let parsed = torrent_from_bytes_ext::<ByteBuf>(data).context("V1 清单字段错误")?;
    ensure!(parsed.info_bytes.0 == raw, "BT 清单范围异常");
    let info = parsed.meta.info;
    ensure!(
        info.length.is_some() != info.files.is_some()
            && !info.private
            && (1..=64 << 20).contains(&info.piece_length),
        "不支持此种子清单"
    );
    segment(std::str::from_utf8(
        info.name.as_ref().context("缺少种子名称")?.0,
    )?)?;
    let mut paths = Paths::default();
    let mut total = 0u64;
    let mut selection = VideoSelection::new(episode_file);
    for (index, item) in info.iter_file_details()?.enumerate() {
        let attrs = item.attrs();
        ensure!(
            index < 2048 && !attrs.symlink && !attrs.executable && item.symlink_path.is_none(),
            "种子含特殊文件"
        );
        ensure!(item.len <= 4 << 40, "种子单文件过大");
        total += item.len;
        ensure!(total <= 16 << 40, "种子总容量超限");
        let parts = item
            .filename
            .iter_components()
            .collect::<Result<Vec<_>>>()?;
        paths.insert(&parts)?;
        if attrs.padding {
            continue;
        }
        let Some((name, ext)) = candidate(&parts, item.len)? else {
            continue;
        };
        selection.consider(name, item.len, || (index, name.to_owned(), ext));
    }
    let count = total.div_ceil(info.piece_length as u64);
    ensure!(
        count != 0 && count * 20 == info.pieces.0.len() as u64,
        "分片数量不一致"
    );
    let (bytes, (index, name, extension)) = selection.finish()?;
    let torrent = [b"d4:info".as_slice(), parsed.info_bytes.0, b"e"].concat();
    Ok(Video {
        index,
        name,
        bytes,
        extension,
        piece: info.piece_length,
        torrent,
        peers,
        v2: None,
    })
}

pub(crate) struct VideoSelection<'a, T> {
    episode_file: Option<&'a str>,
    best: Option<(u64, T)>,
    tied: bool,
}

impl<'a, T> VideoSelection<'a, T> {
    pub(crate) fn new(episode_file: Option<&'a str>) -> Self {
        Self {
            episode_file,
            best: None,
            tied: false,
        }
    }

    pub(crate) fn consider(&mut self, name: &str, bytes: u64, item: impl FnOnce() -> T) {
        if self.episode_file.is_some_and(|wanted| wanted != name) {
            return;
        }
        if let Some((previous, _)) = &self.best {
            if self.episode_file.is_some() || bytes == *previous {
                self.tied = true;
                return;
            }
            if bytes < *previous {
                return;
            }
        }
        self.best = Some((bytes, item()));
        self.tied = false;
    }

    pub(crate) fn finish(self) -> Result<(u64, T)> {
        if self.episode_file.is_some() {
            ensure!(!self.tied, "种子有多个同名剧集视频，无法确定播放文件");
            return self.best.context("种子没有指定的剧集视频文件");
        }
        self.best.filter(|_| !self.tied).context("找不到唯一正片")
    }
}

pub(crate) fn candidate<'a>(parts: &[&'a str], length: u64) -> Result<Option<(&'a str, String)>> {
    let name = parts[parts.len() - 1];
    let path = Path::new(name);
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if !matches!(
        ext.as_str(),
        "mp4" | "m4v" | "mov" | "mkv" | "webm" | "avi" | "ts" | "m2ts" | "flv"
    ) || length < 12
    {
        return Ok(None);
    }
    let stem = path
        .file_stem()
        .and_then(|s| s.to_str())
        .context("影片名无效")?;
    if BAD_SUFFIX.is_match(stem)
        || (DOUBLE_SUFFIX.is_match(stem) && !WEB_DOMAIN.is_match(stem))
        || EXCERPT.is_match(stem)
        || parts[..parts.len() - 1]
            .iter()
            .any(|part| EXTRAS.iter().any(|name| name.eq_ignore_ascii_case(part)))
    {
        return Ok(None);
    }
    Ok(Some((name, ext)))
}

pub(crate) fn segment(value: &str) -> Result<()> {
    ensure!(
        !value.is_empty()
            && value.encode_utf16().count() <= 240
            && !value.ends_with(['.', ' '])
            && !value
                .chars()
                .any(|c| c.is_control() || "<>:\"/\\|?*".contains(c))
            && !DEVICE.is_match(value),
        "种子含不安全的路径"
    );
    Ok(())
}

pub(crate) type Entry<'a> = BencodeValue<ByteBuf<'a>>;
pub(crate) type Dictionary<'a> = std::collections::HashMap<ByteBuf<'a>, Entry<'a>>;

pub(crate) fn dictionary<'a, 'b>(entry: &'b Entry<'a>) -> Result<&'b Dictionary<'a>> {
    match entry {
        Entry::Dict(value) => Ok(value),
        _ => anyhow::bail!("种子文件条目异常"),
    }
}

pub(crate) fn text<'a>(entry: &Entry<'a>) -> Result<&'a str> {
    match entry {
        Entry::Bytes(bytes) => Ok(std::str::from_utf8(bytes.0)?),
        _ => anyhow::bail!("种子文件名不是有效字符串"),
    }
}

#[derive(Default)]
pub(crate) struct Paths {
    files: HashSet<String>,
    folders: HashSet<String>,
}

impl Paths {
    pub(crate) fn insert(&mut self, parts: &[&str]) -> Result<()> {
        ensure!(!parts.is_empty() && parts.len() <= 32, "种子路径布局异常");
        for part in parts {
            segment(part)?;
        }
        let normalized = parts.join("/").to_lowercase();
        ensure!(
            self.files.insert(normalized.clone()) && !self.folders.contains(&normalized),
            "种子路径重复或碰撞"
        );
        for (pos, _) in normalized.match_indices('/') {
            let folder = &normalized[..pos];
            ensure!(!self.files.contains(folder), "种子目录与文件同名");
            self.folders.insert(folder.to_owned());
        }
        Ok(())
    }
}

fn validate_other_paths(info: &Dictionary<'_>) -> Result<()> {
    if let Some(name) = info.get(&ByteBuf(b"name.utf-8")) {
        segment(text(name)?)?;
    }
    if let Some(Entry::List(files)) = info.get(&ByteBuf(b"files")) {
        ensure!((1..=2048).contains(&files.len()), "种子文件数量异常");
        let mut paths = Paths::default();
        for entry in files {
            let entry = dictionary(entry)?;
            let Some(Entry::List(path)) = entry
                .get(&ByteBuf(b"path.utf-8"))
                .or_else(|| entry.get(&ByteBuf(b"path")))
            else {
                anyhow::bail!("种子路径布局异常");
            };
            paths.insert(&path.iter().map(text).collect::<Result<Vec<_>>>()?)?;
        }
    }
    Ok(())
}

pub fn validate_encoding(data: &[u8]) -> Result<()> {
    ensure!(
        encoding_prefix(data, false)?.0 == data.len(),
        "种子清单末尾有多余内容"
    );
    Ok(())
}

// Return exact slices of the original bencoding. BEP 9 data messages have a
// binary suffix, and re-encoding an info dictionary could change its identity.
pub(crate) fn encoding_prefix(data: &[u8], canonical: bool) -> Result<(usize, Option<&[u8]>)> {
    fn string<'a>(data: &mut &'a [u8], canonical: bool) -> Result<&'a [u8]> {
        let end = data
            .iter()
            .take(9)
            .position(|&byte| byte == b':')
            .context("种子的字符串编码异常")?;
        ensure!(
            end > 0 && data[..end].iter().all(u8::is_ascii_digit),
            "种子的字符串编码异常"
        );
        ensure!(
            !canonical || end == 1 || data[0] != b'0',
            "V2 字符串长度编码异常"
        );
        let size = std::str::from_utf8(&data[..end])?.parse::<usize>()?;
        ensure!(size <= data.len() - end - 1, "种子的字符串不完整");
        let (value, rest) = data[end + 1..].split_at(size);
        *data = rest;
        Ok(value)
    }
    fn value<'a>(
        data: &mut &'a [u8],
        depth: usize,
        tokens: &mut usize,
        canonical: bool,
        info: &mut Option<&'a [u8]>,
    ) -> Result<()> {
        *tokens += 1;
        ensure!(depth <= 38 && *tokens <= 200_000, "种子编码超出限制");
        match data.first().copied().context("种子编码提前结束")? {
            marker @ (b'd' | b'l') => {
                *data = &data[1..];
                let mut keys = HashSet::new();
                let mut previous = None;
                while data.first() != Some(&b'e') {
                    let mut capture = false;
                    if marker == b'd' {
                        let key = string(data, canonical)?;
                        if canonical {
                            ensure!(previous.is_none_or(|last| last < key), "V2 清单键顺序异常");
                            previous = Some(key);
                        }
                        capture = depth == 0 && key == b"info";
                        ensure!(
                            key.len() <= 1024 && keys.insert(key),
                            "种子字典键异常或重复"
                        );
                    }
                    let before = *data;
                    value(data, depth + 1, tokens, canonical, info)?;
                    if capture {
                        *info = Some(&before[..before.len() - data.len()]);
                    }
                }
                *data = &data[1..];
            }
            b'i' => {
                let end = data
                    .iter()
                    .take(22)
                    .position(|&byte| byte == b'e')
                    .context("种子的整数编码异常")?;
                let repr = std::str::from_utf8(&data[1..end])?;
                let n = repr.parse::<i64>()?;
                ensure!(!canonical || n.to_string() == repr, "V2 整数编码异常");
                *data = &data[end + 1..];
            }
            b'0'..=b'9' => {
                string(data, canonical)?;
            }
            _ => anyhow::bail!("种子编码异常"),
        }
        Ok(())
    }
    let mut remaining = data;
    let mut info = None;
    value(&mut remaining, 0, &mut 0, canonical, &mut info)?;
    Ok((data.len() - remaining.len(), info))
}

pub fn matches_container(ext: &str, bytes: &[u8]) -> bool {
    if bytes.len() < 12
        || [b"MZ".as_slice(), b"\x7fELF", b"#!"]
            .iter()
            .any(|header| bytes.starts_with(header))
    {
        return false;
    }
    match ext {
        "mp4" | "m4v" | "mov" => {
            let mut position = 0;
            while position <= 4096 && position + 8 <= bytes.len() {
                let size =
                    u32::from_be_bytes(bytes[position..position + 4].try_into().unwrap()) as usize;
                let kind = &bytes[position + 4..position + 8];
                if kind == b"ftyp" {
                    return (16..=bytes.len() - position).contains(&size);
                }
                if kind == b"moov" && ext == "mov" {
                    return size >= 8;
                }
                // Apple accepts QuickTime files whose media data comes before the index.
                if !cfg!(windows) && kind == b"mdat" && ext == "mov" {
                    return match size {
                        1 => bytes
                            .get(position + 8..position + 16)
                            .is_some_and(|size| u64::from_be_bytes(size.try_into().unwrap()) >= 16),
                        size => size >= 8,
                    };
                }
                if size < 8
                    || size > bytes.len() - position
                    || !matches!(kind, b"free" | b"skip" | b"wide")
                {
                    return false;
                }
                position += size;
            }
            false
        }
        "mkv" | "webm" => {
            if !bytes.starts_with(&[0x1a, 0x45, 0xdf, 0xa3]) {
                return false;
            }
            let mut header = &bytes[4..];
            let Some(size) = ebml_number(&mut header, true) else {
                return false;
            };
            let size = size as usize;
            if size > 4096 || size > header.len() {
                return false;
            }
            header = &header[..size];
            while !header.is_empty() {
                let Some(id) = ebml_number(&mut header, false) else {
                    return false;
                };
                let Some(size) = ebml_number(&mut header, true) else {
                    return false;
                };
                if size > header.len() as u64 {
                    return false;
                }
                let (element, rest) = header.split_at(size as usize);
                if id == 0x4282 {
                    return matches!(element, b"matroska" | b"webm");
                }
                header = rest;
            }
            false
        }
        "avi" => bytes.starts_with(b"RIFF") && &bytes[8..12] == b"AVI ",
        "flv" => {
            bytes.starts_with(b"FLV\x01")
                && bytes[4] & !5 == 0
                && (9..=1024).contains(&u32::from_be_bytes(bytes[5..9].try_into().unwrap()))
        }
        "ts" => [0, 188, 376].iter().all(|&i| bytes.get(i) == Some(&0x47)),
        "m2ts" => [4, 196, 388].iter().all(|&i| bytes.get(i) == Some(&0x47)),
        _ => false,
    }
}

fn ebml_number(data: &mut &[u8], size: bool) -> Option<u64> {
    let first = *data.first()?;
    let count = first.leading_zeros() as usize + 1;
    if count > 8 || (!size && count > 4) || data.len() < count {
        return None;
    }
    let mut value = u64::from(if size {
        first & (0xffu16 >> count) as u8
    } else {
        first
    });
    for byte in &data[1..count] {
        value = (value << 8) | u64::from(*byte);
    }
    *data = &data[count..];
    Some(value)
}
