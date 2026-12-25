use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use librqbit::{
    AddTorrent, AddTorrentOptions, AddTorrentResponse, ByteBuf, Magnet, Session,
    torrent_from_bytes_ext,
};
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;

pub struct Video {
    pub index: usize,
    pub name: String,
    pub bytes: u64,
    pub extension: String,
    pub piece: u32,
    pub torrent: Vec<u8>,
    pub peers: Vec<SocketAddr>,
}

pub async fn resolve(
    session: &Arc<Session>,
    input: &str,
    metadata: Option<&str>,
    peer: Option<SocketAddr>,
) -> Result<Video> {
    let mut peers = vec![];
    let mut expected = None;
    let data = if input.starts_with("magnet:") {
        let id = Magnet::parse(input)?.as_id20().context("无效的磁力链接")?;
        expected = Some(id);
        if let Some(data) = metadata {
            ensure!(data.len() <= 2_796_204, "BT 清单过大");
            STANDARD.decode(data)?
        } else {
            // Do not forward user-supplied trackers, web seeds or peer addresses.
            let magnet = Magnet::from_id20(id, vec![], None).to_string();
            let options = AddTorrentOptions {
                list_only: true,
                initial_peers: peer.map(|address| vec![address]),
                ..Default::default()
            };
            let AddTorrentResponse::ListOnly(list) = session
                .add_torrent(AddTorrent::from_url(magnet), Some(options))
                .await?
            else {
                anyhow::bail!("未取得种子清单")
            };
            peers = list.seen_peers;
            list.torrent_bytes.to_vec()
        }
    } else {
        let path = Path::new(input);
        ensure!(
            path.is_absolute()
                && path
                    .extension()
                    .is_some_and(|s| s.eq_ignore_ascii_case("torrent")),
            "请选择种子文件"
        );
        let info = tokio::fs::metadata(path).await?;
        ensure!(info.is_file() && info.len() <= 8 << 20, "种子清单过大");
        tokio::fs::read(path).await?
    };
    let parsed = torrent_from_bytes_ext::<ByteBuf>(&data)?;
    ensure!(
        expected.is_none_or(|id| id == parsed.meta.info_hash),
        "BT 清单与磁力链接不一致"
    );
    let info = parsed.meta.info;
    ensure!(
        !info.private && (16384..=32 << 20).contains(&info.piece_length),
        "不支持此种子清单"
    );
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
        ensure!(item.len <= (4 << 40), "种子单文件过大");
        total += item.len;
        if attrs.padding {
            continue;
        }
        let path = item.filename.to_pathbuf()?;
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .context("影片名无效")?;
        ensure!(
            !name.chars().any(char::is_control) && name.len() <= 1024,
            "影片名无效"
        );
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
        count <= 500000 && count * 20 == info.pieces.0.len() as u64,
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

pub fn matches_container(ext: &str, bytes: &[u8]) -> bool {
    if bytes.len() < 12 {
        return false;
    }
    match ext {
        "mp4" | "m4v" | "mov" => {
            let size = u32::from_be_bytes(bytes[..4].try_into().unwrap()) as usize;
            (&bytes[4..8] == b"ftyp" && (16..=bytes.len()).contains(&size))
                || (ext == "mov" && matches!(&bytes[4..8], b"moov" | b"wide" | b"mdat"))
        }
        "mkv" | "webm" => {
            bytes.starts_with(&[0x1a, 0x45, 0xdf, 0xa3])
                && (bytes.windows(8).any(|s| s == b"matroska")
                    || bytes.windows(4).any(|s| s == b"webm"))
        }
        "avi" => bytes.starts_with(b"RIFF") && &bytes[8..12] == b"AVI ",
        "flv" => bytes.starts_with(b"FLV\x01"),
        "ts" => [0, 188, 376].iter().all(|&i| bytes.get(i) == Some(&0x47)),
        "m2ts" => [4, 196, 388].iter().all(|&i| bytes.get(i) == Some(&0x47)),
        _ => false,
    }
}
