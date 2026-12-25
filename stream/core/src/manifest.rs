use crate::{TRACKERS, safety::MediaSafety};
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

const MAX_METADATA: usize = 8 << 20;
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

pub struct MagnetInput {
    pub id: Id20,
    pub trackers: Vec<String>,
}

impl MagnetInput {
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
            id: hash.context("共享 BT 内核需要 v1 磁力标识")?,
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
}

pub async fn fetch(
    session: &Arc<Session>,
    magnet: &MagnetInput,
    peers: Vec<SocketAddr>,
) -> Result<(Vec<u8>, Vec<SocketAddr>)> {
    let address = Magnet::from_id20(magnet.id, vec![], None).to_string();
    let options = AddTorrentOptions {
        list_only: true,
        trackers: Some(magnet.trackers.clone()),
        initial_peers: Some(peers),
        ..Default::default()
    };
    let AddTorrentResponse::ListOnly(list) = session
        .add_torrent(AddTorrent::from_url(address), Some(options))
        .await?
    else {
        anyhow::bail!("未取得种子清单")
    };
    Ok((list.torrent_bytes.to_vec(), list.seen_peers))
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

pub fn validate(
    data: &[u8],
    expected: Option<Id20>,
    peers: Vec<SocketAddr>,
    safety: &MediaSafety,
) -> Result<Video> {
    ensure!(
        data.first() == Some(&b'd') && data.len() <= MAX_METADATA,
        "种子清单大小或编码异常"
    );
    safety.inspect(data, "metadata.torrent")?;
    validate_encoding(data)?;
    let parsed = torrent_from_bytes_ext::<ByteBuf>(data)?;
    ensure!(
        expected.is_none_or(|id| id == parsed.meta.info_hash),
        "BT 清单与磁力链接不一致"
    );
    validate_other_paths(parsed.info_bytes.0)?;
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
    let mut best = None;
    let mut largest = 0;
    let mut tied = false;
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
        ) || item.len < 12
        {
            continue;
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
            continue;
        }
        if item.len > largest {
            largest = item.len;
            best = Some((index, name.to_owned(), ext));
            tied = false;
        } else if item.len == largest {
            tied = true;
        }
    }
    let count = total.div_ceil(info.piece_length as u64);
    ensure!(
        count != 0 && count * 20 == info.pieces.0.len() as u64,
        "分片数量不一致"
    );
    let (index, name, extension) = best.filter(|_| !tied).context("找不到唯一正片")?;
    let torrent = [b"d4:info".as_slice(), parsed.info_bytes.0, b"e"].concat();
    Ok(Video {
        index,
        name,
        bytes: largest,
        extension,
        piece: info.piece_length,
        torrent,
        peers,
    })
}

fn segment(value: &str) -> Result<()> {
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

type Entry<'a> = BencodeValue<ByteBuf<'a>>;
type Dictionary<'a> = std::collections::HashMap<ByteBuf<'a>, Entry<'a>>;

fn dictionary<'a, 'b>(entry: &'b Entry<'a>) -> Result<&'b Dictionary<'a>> {
    match entry {
        Entry::Dict(value) => Ok(value),
        _ => anyhow::bail!("种子文件条目异常"),
    }
}

fn text<'a>(entry: &Entry<'a>) -> Result<&'a str> {
    match entry {
        Entry::Bytes(bytes) => Ok(std::str::from_utf8(bytes.0)?),
        _ => anyhow::bail!("种子文件名不是有效字符串"),
    }
}

#[derive(Default)]
struct Paths {
    files: HashSet<String>,
    folders: HashSet<String>,
}

impl Paths {
    fn insert(&mut self, parts: &[&str]) -> Result<()> {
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

fn validate_other_paths(input: &[u8]) -> Result<()> {
    let value = dyn_from_bytes::<ByteBuf>(input)?;
    let info = dictionary(&value)?;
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
    // A v1 magnet can describe a hybrid torrent even when its URL omits
    // btmh. We only stream the v1 projection, but still validate the other tree.
    if let Some(tree) = info.get(&ByteBuf(b"file tree")) {
        ensure!(
            matches!(info.get(&ByteBuf(b"meta version")), Some(Entry::Integer(2))),
            "BT 文件树版本异常"
        );
        let Some(Entry::Integer(piece)) = info.get(&ByteBuf(b"piece length")) else {
            anyhow::bail!("BT 文件树缺少分片大小");
        };
        ensure!(
            (16384..=64 << 20).contains(piece) && (*piece as u64).is_power_of_two(),
            "BT 文件树分片大小异常"
        );
        let mut paths = Paths::default();
        let bytes = walk_tree(dictionary(tree)?, &mut Vec::new(), &mut paths)?;
        ensure!(bytes != 0, "BT 文件树为空");
    }
    Ok(())
}

fn walk_tree<'a>(
    tree: &Dictionary<'a>,
    parts: &mut Vec<&'a str>,
    paths: &mut Paths,
) -> Result<u64> {
    ensure!(parts.len() <= 32 && !tree.is_empty(), "BT 文件树布局异常");
    let mut total = 0u64;
    for (name, value) in tree {
        let name = std::str::from_utf8(name.0)?;
        let child = dictionary(value)?;
        if name.is_empty() {
            ensure!(
                tree.len() == 1 && paths.files.len() < 2048,
                "BT 文件树布局异常"
            );
            paths.insert(parts)?;
            let Some(Entry::Integer(length)) = child.get(&ByteBuf(b"length")) else {
                anyhow::bail!("种子缺少有效的大小字段");
            };
            let flags = child
                .get(&ByteBuf(b"attr"))
                .map(text)
                .transpose()?
                .unwrap_or("");
            ensure!(
                (0..=4 << 40).contains(length)
                    && !flags.contains('l')
                    && !child.contains_key(&ByteBuf(b"symlink path")),
                "种子含非法大小或链接文件"
            );
            total += *length as u64;
        } else {
            segment(name)?;
            parts.push(name);
            total += walk_tree(child, parts, paths)?;
            parts.pop();
        }
        ensure!(total <= 16 << 40, "种子总容量超限");
    }
    Ok(total)
}

pub fn validate_encoding(data: &[u8]) -> Result<()> {
    fn string<'a>(data: &mut &'a [u8]) -> Result<&'a [u8]> {
        let end = data
            .iter()
            .take(9)
            .position(|&byte| byte == b':')
            .context("种子的字符串编码异常")?;
        ensure!(
            end > 0 && data[..end].iter().all(u8::is_ascii_digit),
            "种子的字符串编码异常"
        );
        let size = std::str::from_utf8(&data[..end])?.parse::<usize>()?;
        ensure!(size <= data.len() - end - 1, "种子的字符串不完整");
        let (value, rest) = data[end + 1..].split_at(size);
        *data = rest;
        Ok(value)
    }
    fn value(data: &mut &[u8], depth: usize, tokens: &mut usize) -> Result<()> {
        *tokens += 1;
        ensure!(depth <= 38 && *tokens <= 200_000, "种子编码超出限制");
        match data.first().copied().context("种子编码提前结束")? {
            marker @ (b'd' | b'l') => {
                *data = &data[1..];
                let mut keys = HashSet::new();
                while data.first() != Some(&b'e') {
                    if marker == b'd' {
                        let key = string(data)?;
                        ensure!(
                            key.len() <= 1024 && keys.insert(key),
                            "种子字典键异常或重复"
                        );
                    }
                    value(data, depth + 1, tokens)?;
                }
                *data = &data[1..];
            }
            b'i' => {
                let end = data
                    .iter()
                    .take(22)
                    .position(|&byte| byte == b'e')
                    .context("种子的整数编码异常")?;
                std::str::from_utf8(&data[1..end])?.parse::<i64>()?;
                *data = &data[end + 1..];
            }
            b'0'..=b'9' => {
                string(data)?;
            }
            _ => anyhow::bail!("种子编码异常"),
        }
        Ok(())
    }
    let mut remaining = data;
    value(&mut remaining, 0, &mut 0)?;
    ensure!(remaining.is_empty(), "种子清单末尾有多余内容");
    Ok(())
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
