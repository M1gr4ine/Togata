use anyhow::{Context, Result, ensure};
use librqbit_bencode::{BencodeValue, ByteBuf, dyn_from_bytes};
#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
use std::collections::HashSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use togata_stream::mobile::is_public_peer;
#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
use togata_stream::mobile::{HTTPS_TRACKERS, tracker_announce};

const MAX_PEERS: usize = 40;

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
async fn peers(hash: &[u8; 20], left: u64) -> Result<Vec<SocketAddr>> {
    let info_hash: String = hash.iter().map(|byte| format!("%{byte:02X}")).collect();
    let mut random = [0; 6];
    getrandom::fill(&mut random).map_err(|_| anyhow::anyhow!("无法生成 BT 查找标识"))?;
    let suffix: String = random.iter().map(|byte| format!("{byte:02x}")).collect();
    let query = format!(
        "?info_hash={info_hash}&peer_id=-TG3100-{suffix}&port=6881&downloaded=0&uploaded=0&left={}&compact=1&numwant={MAX_PEERS}&event=started",
        left.max(1)
    );
    let [first, second, third] = HTTPS_TRACKERS.map(|tracker| format!("{tracker}{query}"));
    let (first, second, third) = tokio::join!(
        tracker_announce(&first),
        tracker_announce(&second),
        tracker_announce(&third)
    );
    let mut results = HashSet::new();
    let mut valid = false;
    for response in [first, second, third] {
        if let Ok(peers) = response.and_then(|bytes| compact(&bytes)) {
            valid = true;
            results.extend(peers);
        }
    }
    if !valid {
        // No URL or info hash is exposed in playback status.
        anyhow::bail!("固定 HTTPS Tracker 均未返回有效节点列表");
    }
    Ok(results.into_iter().take(MAX_PEERS).collect())
}

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
mod supplemental {
    use super::peers;
    use crate::{
        Transfer, add_video,
        manifest::{self, MagnetInput, Video},
        prioritized_peers,
    };
    use anyhow::Result;
    use librqbit::{AddTorrentOptions, ManagedTorrent, Session, dht::Id20};
    use serde_json::json;
    use std::{net::SocketAddr, path::Path, sync::Arc, time::Duration};

    impl Transfer {
        pub(crate) async fn discover(&self, hash: Id20) -> Option<Vec<SocketAddr>> {
            let left = {
                let mut state = self.state.lock().unwrap();
                state["discovery"] = json!("https");
                state["bytes"].as_u64().unwrap_or(1)
            };
            match peers(&hash.0, left).await {
                Ok(peers) if !peers.is_empty() => {
                    self.state.lock().unwrap()["discovery"] = json!("peers");
                    Some(peers)
                }
                Ok(_) => {
                    self.state.lock().unwrap()["discovery"] = json!("empty");
                    None
                }
                Err(_) => {
                    self.state.lock().unwrap()["discovery"] = json!("unavailable");
                    None
                }
            }
        }

        pub(crate) async fn metadata_with_discovery(
            &self,
            session: &Arc<Session>,
            input: &MagnetInput,
            fetch: impl Future<Output = Result<(Vec<u8>, Vec<SocketAddr>)>>,
            lookup: &mut Option<impl Future<Output = Option<Vec<SocketAddr>>> + Unpin>,
        ) -> Result<(Vec<u8>, Vec<SocketAddr>)> {
            let Some(extras) = lookup.as_mut() else {
                return fetch.await;
            };
            // Borrow the same lookup across both stages. If metadata arrives
            // first, the header can still use the in-flight HTTPS response.
            tokio::pin!(fetch);
            let peers = tokio::select! {
                result = &mut fetch => return result,
                peers = async {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    extras.await
                } => peers,
            };
            *lookup = None;
            let Some(peers) = peers else {
                return fetch.await;
            };
            let alternate = manifest::fetch(session, input, peers.clone());
            tokio::pin!(alternate);
            let (data, seen) = tokio::select! {
                result = &mut alternate => {
                    match result { Ok(meta) => Ok(meta), Err(_) => fetch.await }
                }
                result = &mut fetch => {
                    match result { Ok(meta) => Ok(meta), Err(_) => alternate.await }
                }
            }?;
            Ok((data, prioritized_peers(peers, seen)))
        }

        pub(crate) async fn head_with_discovery(
            &self,
            session: &Arc<Session>,
            torrent: &Arc<ManagedTorrent>,
            video: &Video,
            discover: Option<impl Future<Output = Option<Vec<SocketAddr>>>>,
            make_options: impl FnOnce(Vec<SocketAddr>) -> AddTorrentOptions,
            folder: &Path,
        ) -> Result<Arc<ManagedTorrent>> {
            let read = self.prepare(torrent, video, folder);
            let Some(discover) = discover else {
                read.await?;
                return Ok(torrent.clone());
            };
            // Restart stalled startup at most once, before exposing the playback URL.
            // librqbit only accepts our discovered addresses as initial peers.
            tokio::pin!(read);
            let grace = async {
                tokio::time::sleep(Duration::from_secs(2)).await;
                if torrent
                    .stats()
                    .live
                    .is_some_and(|s| s.snapshot.peer_stats.seen != 0)
                {
                    tokio::time::sleep(Duration::from_secs(6)).await;
                }
            };
            let stalled = async {
                let started = self.state.lock().unwrap()["discovery"] == "https";
                if started {
                    // Keep polling a pending response during the grace period.
                    let (_, peers) = tokio::join!(grace, discover);
                    return peers;
                }
                grace.await;
                if has_payload(torrent) {
                    return None;
                }
                discover.await
            };
            tokio::select! {
                result = &mut read => { result?; Ok(torrent.clone()) }
                peers = stalled => {
                    let Some(peers) = peers.filter(|_| !has_payload(torrent)) else {
                        read.await?;
                        return Ok(torrent.clone());
                    };
                    session.delete(torrent.id().into(), false).await?;
                    let shared = prioritized_peers(peers, video.peers.clone());
                    let restarted = add_video(session, video, make_options(shared)).await?;
                    self.prepare(&restarted, video, folder).await?;
                    Ok(restarted)
                }
            }
        }
    }

    fn has_payload(torrent: &Arc<ManagedTorrent>) -> bool {
        torrent
            .stats()
            .live
            .is_some_and(|s| s.snapshot.fetched_bytes != 0)
    }
}

pub fn compact(data: &[u8]) -> Result<Vec<SocketAddr>> {
    ensure!(data.len() <= 16 << 10, "BT 节点列表过大");
    crate::manifest::validate_encoding(data)?;
    let BencodeValue::Dict(values) = dyn_from_bytes::<ByteBuf>(data)? else {
        anyhow::bail!("BT 节点列表格式异常")
    };
    ensure!(
        !values.contains_key(&ByteBuf(b"failure reason")),
        "BT 节点查询失败"
    );
    let mut result = Vec::new();
    let mut found = false;
    for (key, width) in [(b"peers".as_slice(), 4), (b"peers6".as_slice(), 16)] {
        let Some(value) = values.get(&ByteBuf(key)) else {
            continue;
        };
        found = true;
        let BencodeValue::Bytes(bytes) = value else {
            anyhow::bail!("BT 节点列表格式不支持")
        };
        ensure!(bytes.0.len() % (width + 2) == 0, "BT 节点地址不完整");
        for pair in bytes.0.chunks_exact(width + 2) {
            let ip = match width {
                4 => IpAddr::V4(Ipv4Addr::from(<[u8; 4]>::try_from(&pair[..width])?)),
                _ => IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(&pair[..width])?)),
            };
            let port = u16::from_be_bytes([pair[width], pair[width + 1]]);
            if port != 0 && is_public_peer(ip) && result.len() < MAX_PEERS {
                result.push(SocketAddr::new(ip, port));
            }
        }
    }
    found.then_some(result).context("BT Tracker 没有返回列表")
}
