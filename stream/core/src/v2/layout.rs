//! BEP 52 file trees. Piece indices are global, Merkle trees are per file.
use super::{BLOCK, Hash, merkle, sha256};
use crate::manifest::{
    Dictionary, Entry, Identity, Paths, Video, candidate, dictionary, segment, text,
};
use anyhow::{Context, Result, ensure};
use librqbit::{ByteBuf, dht::Id20};
use std::{collections::HashMap, net::SocketAddr};

pub(crate) struct Layout {
    pub wire: Id20,
    pub root: Hash,
    pub first: u32,
    pub count: u32,
    pub total: u32,
    pub piece: u32,
    pub bytes: u64,
    pub layer: Option<Vec<Hash>>,
    pub(super) hybrid: Option<Hybrid>,
}

pub(super) struct Hybrid {
    pub total_bytes: u64,
    pub pieces: Vec<u8>,
}

struct File<'a> {
    parts: Vec<&'a str>,
    bytes: u64,
    root: Option<Hash>,
    first: u32,
    count: u32,
}

fn length(dict: &Dictionary<'_>) -> Result<u64> {
    let Some(Entry::Integer(n)) = dict.get(&ByteBuf(b"length")) else {
        anyhow::bail!("种子缺少文件大小")
    };
    ensure!((0..=4 << 40).contains(n), "种子文件大小异常");
    Ok(*n as u64)
}

fn flags<'a>(dict: &Dictionary<'a>) -> Result<&'a str> {
    let flags = dict
        .get(&ByteBuf(b"attr"))
        .map(text)
        .transpose()?
        .unwrap_or("");
    ensure!(
        !flags.contains(['l', 'x']) && !dict.contains_key(&ByteBuf(b"symlink path")),
        "种子含链接或特殊文件"
    );
    Ok(flags)
}

#[derive(Default)]
struct Tree<'a> {
    paths: Paths,
    files: Vec<File<'a>>,
    total: u64,
    pieces: u32,
}

impl<'a> Tree<'a> {
    fn visit(&mut self, node: &Dictionary<'a>, parts: &mut Vec<&'a str>, piece: u32) -> Result<()> {
        ensure!(parts.len() <= 32 && !node.is_empty(), "BT 文件树布局异常");
        let mut children: Vec<_> = node.iter().collect();
        // The bencode decoder returns a HashMap. Restore the bytewise order
        // before assigning the global piece numbers used by the wire protocol.
        children.sort_unstable_by_key(|(name, _)| name.0);
        for (name, child) in children {
            let name = std::str::from_utf8(name.0)?;
            let child = dictionary(child)?;
            if !name.is_empty() {
                segment(name)?;
                parts.push(name);
                self.visit(child, parts, piece)?;
                parts.pop();
                continue;
            }
            ensure!(
                node.len() == 1 && self.files.len() < 2048,
                "BT 文件树布局异常"
            );
            self.paths.insert(parts)?;
            ensure!(!flags(child)?.contains('p'), "V2 文件树含填充文件");
            let bytes = length(child)?;
            let root = match (bytes, child.get(&ByteBuf(b"pieces root"))) {
                (0, None) => None,
                (1.., Some(Entry::Bytes(root))) => {
                    Some(root.0.try_into().context("V2 根哈希长度异常")?)
                }
                _ => anyhow::bail!("V2 文件根哈希异常"),
            };
            self.total += bytes;
            ensure!(self.total <= 16 << 40, "种子总容量超限");
            let count = u32::try_from(bytes.div_ceil(u64::from(piece)))?;
            self.files.push(File {
                parts: parts.clone(),
                bytes,
                root,
                first: self.pieces,
                count,
            });
            self.pieces = self.pieces.checked_add(count).context("种子分片数量超限")?;
        }
        Ok(())
    }
}

fn path<'a>(value: &Entry<'a>) -> Result<Vec<&'a str>> {
    let Entry::List(parts) = value else {
        anyhow::bail!("混合种子路径异常")
    };
    ensure!((1..=32).contains(&parts.len()), "混合种子路径层次异常");
    let names = parts.iter().map(text).collect::<Result<Vec<_>>>()?;
    for part in &names {
        segment(part)?;
    }
    Ok(names)
}

// A hybrid must describe the very same files in the very same order. Only
// explicit zero padding may occupy the gaps between aligned v2 files.
fn hybrid(
    info: &Dictionary<'_>,
    name: &str,
    tree: &Tree<'_>,
    piece: u64,
    required: bool,
) -> Result<Option<Hybrid>> {
    let files = info.get(&ByteBuf(b"files"));
    let single = info.contains_key(&ByteBuf(b"length"));
    let pieces = info.get(&ByteBuf(b"pieces"));
    if files.is_none() && !single && pieces.is_none() {
        ensure!(!required, "磁力中的 V1 标识没有对应的种子清单");
        return Ok(None);
    }
    let Some(Entry::Bytes(pieces)) = pieces else {
        anyhow::bail!("混合种子缺少 V1 分片表")
    };
    ensure!(files.is_some() != single, "混合种子文件布局异常");
    let mut total = 0;
    if let Some(entries) = files {
        let Entry::List(entries) = entries else {
            anyhow::bail!("混合种子文件表异常")
        };
        ensure!((1..=2048).contains(&entries.len()), "种子文件数量异常");
        let mut real = tree.files.iter();
        let mut aliases = Paths::default();
        let mut paths = Paths::default();
        let mut pads = std::collections::HashSet::new();
        for entry in entries {
            let entry = dictionary(entry)?;
            let size = length(entry)?;
            let parts = path(entry.get(&ByteBuf(b"path")).context("混合种子缺少路径")?)?;
            let alias = entry.get(&ByteBuf(b"path.utf-8")).map(path).transpose()?;
            if flags(entry)?.contains('p') {
                ensure!(
                    size > 0 && size == (piece - total % piece) % piece,
                    "混合种子填充错位"
                );
                ensure!(
                    alias.as_ref().is_none_or(|a| a == &parts),
                    "混合种子填充路径异常"
                );
                // BEP 47 permits repeated .pad/<length> entries.
                if pads.insert(parts.clone()) {
                    paths.insert(&parts)?;
                    aliases.insert(&parts)?;
                }
            } else {
                paths.insert(&parts)?;
                aliases.insert(alias.as_deref().unwrap_or(&parts))?;
                let file = real.next().context("混合种子文件数量不一致")?;
                ensure!(
                    parts == file.parts
                        && alias.as_ref().is_none_or(|a| a == &file.parts)
                        && file.bytes == size
                        && total == u64::from(file.first) * piece,
                    "混合种子文件或分片不一致"
                );
            }
            total += size;
            ensure!(total <= 16 << 40, "种子总容量超限");
        }
        ensure!(real.next().is_none(), "混合种子文件数量不一致");
    } else {
        total = length(info)?;
        ensure!(
            tree.files.len() == 1 && tree.files[0].parts == [name] && total == tree.files[0].bytes,
            "混合种子单文件不一致"
        );
    }
    ensure!(
        total.div_ceil(piece) == u64::from(tree.pieces)
            && pieces.0.len() as u64 == u64::from(tree.pieces) * 20,
        "混合种子 V1 分片数量异常"
    );
    Ok(Some(Hybrid {
        total_bytes: total,
        pieces: pieces.0.to_vec(),
    }))
}

pub(crate) fn layout(
    top: &Dictionary<'_>,
    info: &Dictionary<'_>,
    raw: &[u8],
    expected: Option<Identity>,
    peers: Vec<SocketAddr>,
) -> Result<Video> {
    ensure!(
        matches!(info.get(&ByteBuf(b"meta version")), Some(Entry::Integer(2))),
        "不支持的种子版本"
    );
    ensure!(
        matches!(
            info.get(&ByteBuf(b"private")),
            None | Some(Entry::Integer(0))
        ),
        "不支持私有种子"
    );
    ensure!(!flags(info)?.contains('p'), "种子文件属性异常");
    let Some(Entry::Integer(piece)) = info.get(&ByteBuf(b"piece length")) else {
        anyhow::bail!("V2 缺少分片大小")
    };
    let piece = u32::try_from(*piece)?;
    ensure!(
        (BLOCK as u32..=64 << 20).contains(&piece) && piece.is_power_of_two(),
        "V2 分片大小异常"
    );
    let name = text(info.get(&ByteBuf(b"name")).context("缺少种子名称")?)?;
    segment(name)?;
    if let Some(alias) = info.get(&ByteBuf(b"name.utf-8")) {
        segment(text(alias)?)?;
    }
    let mut tree = Tree::default();
    tree.visit(
        dictionary(info.get(&ByteBuf(b"file tree")).context("缺少 V2 文件树")?)?,
        &mut Vec::new(),
        piece,
    )?;
    let v1 = matches!(
        expected,
        Some(Identity::V1(_) | Identity::V2 { v1: Some(_), .. })
    );
    let hybrid = hybrid(info, name, &tree, piece.into(), v1)?;
    let mut best = None;
    let mut tied = false;
    let mut largest = 0;
    let mut required = HashMap::new();
    for file in &tree.files {
        if file.count > 1 {
            let previous = required.insert(file.root.unwrap(), file.count);
            ensure!(
                previous.is_none_or(|n| n == file.count),
                "V2 文件根哈希冲突"
            );
        }
        if let Some((name, ext)) = candidate(&file.parts, file.bytes)? {
            if file.bytes > largest {
                largest = file.bytes;
                best = Some((file, name.to_owned(), ext));
                tied = false;
            } else if file.bytes == largest {
                tied = true;
            }
        }
    }
    let (file, name, extension) = best.filter(|_| !tied).context("找不到唯一正片")?;
    let root = file.root.context("正片缺少 V2 哈希")?;
    let mut layer = None;
    let mut torrent = [b"d4:info".as_slice(), raw].concat();
    if let Some(layers) = top.get(&ByteBuf(b"piece layers")) {
        let layers = dictionary(layers)?;
        ensure!(layers.len() == required.len(), "V2 分片层数量异常");
        for (key, value) in layers {
            let id: Hash = key.0.try_into().context("V2 分片层标识异常")?;
            let count = required.get(&id).context("未知 V2 分片层")?;
            let Entry::Bytes(bytes) = value else {
                anyhow::bail!("V2 分片层格式异常")
            };
            ensure!(
                bytes.0.len() as u64 == u64::from(*count) * 32,
                "V2 分片层大小不符"
            );
            let hashes = merkle::hashes(bytes.0)?;
            ensure!(
                merkle::root(hashes.clone(), piece) == id,
                "V2 分片层校验失败"
            );
            if id == root {
                layer = Some(hashes);
            }
        }
        // Retain only the two authenticated torrent fields for btKeep.
        torrent.extend_from_slice(b"12:piece layers");
        librqbit_bencode::bencode_serialize_to_writer(layers, &mut torrent)?;
    } else {
        // ut_metadata carries info only. Peers must supply proofs before we
        // can accept any block of a multi-piece file.
        ensure!(
            expected.is_some() || required.is_empty(),
            "本地 V2 种子缺少分片层"
        );
    }
    torrent.push(b'e');
    let wire = Id20::new(sha256(raw)[..20].try_into().unwrap());
    Ok(Video {
        index: 0,
        name,
        bytes: largest,
        extension,
        piece,
        torrent,
        peers,
        v2: Some(Layout {
            wire,
            root,
            first: file.first,
            count: file.count,
            total: tree.pieces,
            piece,
            bytes: largest,
            layer,
            hybrid,
        }),
    })
}
