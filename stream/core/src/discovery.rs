use anyhow::{Result, ensure};
use librqbit_bencode::{BencodeValue, ByteBuf, dyn_from_bytes};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

const MAX_PEERS: usize = 40;

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
pub(crate) use trackers::peers as supplemental_peers;

#[cfg(any(test, windows, target_os = "android", target_vendor = "apple"))]
mod trackers {
    use super::{MAX_PEERS, compact};
    use crate::{dual_stack, peer_pool};
    use anyhow::{Result, ensure};
    use futures_util::{StreamExt, stream::FuturesUnordered};
    use std::{net::SocketAddr, sync::Mutex, time::Duration};
    use togata_stream::mobile::{HTTPS_TRACKERS, tracker_announce};
    use tokio::time::{Instant, timeout_at};

    const COUNT: usize = HTTPS_TRACKERS.len();
    const MAX_AGE: Duration = Duration::from_secs(300);
    const HEDGE: Duration = Duration::from_millis(250);
    const COLLECT: Duration = Duration::from_millis(100);

    // Only per-endpoint timing and outcome, never a hash, query or peer list.
    #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
    enum Outcome {
        Useful,
        Unknown,
        Empty,
        Failed,
    }

    #[derive(Clone, Copy)]
    struct Sample {
        at: Instant,
        outcome: Outcome,
        elapsed: Duration,
    }

    #[derive(Default)]
    struct History {
        network: u64,
        samples: [Option<Sample>; COUNT],
    }

    impl History {
        fn plan(&mut self, network: u64, now: Instant) -> ([usize; COUNT], usize) {
            if self.network != network {
                self.network = network;
                self.samples.fill(None);
            }
            let mut order = std::array::from_fn(|i| i);
            let rank = |i: usize| {
                self.samples[i]
                    .filter(|sample| now.saturating_duration_since(sample.at) < MAX_AGE)
                    .map_or((Outcome::Unknown, Duration::ZERO), |s| {
                        (s.outcome, s.elapsed)
                    })
            };
            order.sort_by_key(|&i| rank(i));
            let first_batch = if rank(order[0]).0 == Outcome::Useful {
                1
            } else {
                2
            };
            (order, first_batch)
        }
    }

    async fn race<F, Fut>(history: &Mutex<History>, query: F) -> Result<Vec<SocketAddr>>
    where
        F: Fn(usize) -> Fut,
        Fut: Future<Output = Result<Vec<SocketAddr>>>,
    {
        let network = peer_pool::generation();
        let started = Instant::now();
        let (order, first_batch) = history.lock().unwrap().plan(network, started);
        let mut remaining = order.into_iter();
        let launch = |i| {
            let request = query(i);
            async move {
                let start = Instant::now();
                (i, request.await, start.elapsed())
            }
        };

        // Fast failure advances the next endpoint immediately. A slow first
        // batch gets a head start but cannot hold the rest until its timeout.
        let mut pending = FuturesUnordered::new();
        for i in remaining.by_ref().take(first_batch) {
            pending.push(launch(i));
        }
        let mut deadline = Instant::now() + HEDGE;
        let mut valid = false;
        let mut peers = Vec::new();
        while !pending.is_empty() {
            let response = if peers.is_empty() && remaining.len() == 0 {
                pending.next().await
            } else {
                timeout_at(deadline, pending.next()).await.unwrap_or(None)
            };
            ensure!(peer_pool::generation() == network, "BT 查找期间网络已切换");
            if let Some((i, result, elapsed)) = response {
                let outcome = match result {
                    Ok(batch) => {
                        valid = true;
                        if batch.is_empty() {
                            Outcome::Empty
                        } else {
                            if peers.is_empty() {
                                deadline = Instant::now() + COLLECT;
                            }
                            peers.extend(batch);
                            Outcome::Useful
                        }
                    }
                    Err(_) => Outcome::Failed,
                };
                let mut history = history.lock().unwrap();
                if history.network == network {
                    history.samples[i] = Some(Sample {
                        at: Instant::now(),
                        outcome,
                        elapsed,
                    });
                }
            } else if !peers.is_empty() {
                break;
            } else if first_batch == 1 {
                // Forget a stalled leader's old timing. A concurrent or late
                // completed request supplies a more useful observation.
                let mut history = history.lock().unwrap();
                let leader = order[0];
                if history.network == network
                    && history.samples[leader].is_some_and(|s| s.at < started)
                {
                    history.samples[leader] = None;
                }
            }
            if peers.len() >= MAX_PEERS {
                break;
            }
            if peers.len() < 4
                && let Some(i) = remaining.next()
            {
                pending.push(launch(i));
                if peers.is_empty() {
                    deadline = Instant::now() + HEDGE;
                }
            }
        }
        ensure!(valid, "固定 HTTPS Tracker 均未返回有效节点列表");
        Ok(dual_stack::balanced(peers, MAX_PEERS))
    }

    #[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
    pub(crate) async fn peers(hash: &[u8; 20], left: u64) -> Result<Vec<SocketAddr>> {
        static HISTORY: std::sync::LazyLock<Mutex<History>> =
            std::sync::LazyLock::new(Default::default);
        let info_hash: String = hash.iter().map(|byte| format!("%{byte:02X}")).collect();
        let mut random = [0; 6];
        getrandom::fill(&mut random).map_err(|_| anyhow::anyhow!("无法生成 BT 查找标识"))?;
        let suffix: String = random.iter().map(|byte| format!("{byte:02x}")).collect();
        let query = format!(
            "?info_hash={info_hash}&peer_id=-TG3100-{suffix}&port=6881&downloaded=0&uploaded=0&left={}&compact=1&numwant={MAX_PEERS}&event=started",
            left.max(1)
        );
        race(&HISTORY, |i| {
            let url = format!("{}{query}", HTTPS_TRACKERS[i]);
            async move { compact(&tracker_announce(&url).await?) }
        })
        .await
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn batch() -> Vec<SocketAddr> {
            (1..=5)
                .map(|port| SocketAddr::from(([8, 8, 8, 8], port)))
                .collect()
        }

        #[tokio::test]
        async fn slow_endpoint_does_not_hold_up_results_or_the_next_lookup() -> Result<()> {
            let history = Mutex::new(History::default());
            let first = race(&history, |i| async move {
                match i {
                    0 => std::future::pending().await,
                    1 => Ok(batch()),
                    _ => panic!("unnecessary third request"),
                }
            });
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(2), first).await??,
                batch()
            );
            let next = race(&history, |i| {
                assert_eq!(i, 1, "only the recent winner should be needed");
                std::future::ready(Ok(batch()))
            })
            .await?;
            assert_eq!(next, batch());
            Ok(())
        }

        #[tokio::test]
        async fn stalled_winner_is_hedged_and_empty_differs_from_failure() -> Result<()> {
            let history = Mutex::new(History::default());
            {
                let mut state = history.lock().unwrap();
                state.network = peer_pool::generation();
                state.samples[2] = Some(Sample {
                    at: Instant::now() - Duration::from_millis(50),
                    outcome: Outcome::Useful,
                    elapsed: Duration::from_millis(25),
                });
            }
            let request = race(&history, |i| async move {
                match i {
                    2 => std::future::pending().await,
                    0 => anyhow::bail!("mock failure"),
                    _ => Ok(batch()),
                }
            });
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(2), request).await??,
                batch()
            );
            assert!(history.lock().unwrap().samples[2].is_none());
            let empty = race(&history, |i| async move {
                if i == 1 {
                    Ok(vec![])
                } else {
                    anyhow::bail!("mock failure")
                }
            })
            .await?;
            assert!(empty.is_empty());
            assert!(
                race(&history, |_| async { anyhow::bail!("mock failure") })
                    .await
                    .is_err()
            );
            Ok(())
        }

        #[test]
        fn recent_results_expire_and_are_scoped_to_the_network() {
            let mut history = History::default();
            let now = Instant::now();
            history.samples[2] = Some(Sample {
                at: now,
                outcome: Outcome::Useful,
                elapsed: Duration::from_millis(50),
            });
            assert_eq!(history.plan(0, now), ([2, 0, 1], 1));
            assert_eq!(history.plan(0, now + MAX_AGE), ([0, 1, 2], 2));
            assert_eq!(history.plan(1, now), ([0, 1, 2], 2));
            assert!(history.samples.iter().all(Option::is_none));
        }
    }
}

#[cfg(any(windows, target_os = "android", target_vendor = "apple"))]
mod supplemental {
    use super::trackers::peers;
    use crate::{
        Transfer, dual_stack,
        manifest::{self, MagnetInput, Video},
        prioritized_peers,
    };
    use anyhow::Result;
    use librqbit::{ManagedTorrent, Session, dht::Id20};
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
            torrent: &Arc<ManagedTorrent>,
            video: &Video,
            discover: Option<impl Future<Output = Option<Vec<SocketAddr>>>>,
            folder: &Path,
        ) -> Result<Arc<ManagedTorrent>> {
            let read = self.prepare(torrent, video, folder);
            let Some(discover) = discover else {
                read.await?;
                return Ok(torrent.clone());
            };
            tokio::pin!(read);
            let stalled = async {
                let started = self.state.lock().unwrap()["discovery"] == "https";
                if !started {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    if torrent
                        .stats()
                        .live
                        .is_some_and(|s| s.snapshot.peer_stats.seen != 0)
                    {
                        tokio::time::sleep(Duration::from_secs(6)).await;
                    }
                    // Keep the existing opt-in and no-payload requirement for
                    // a new lookup. An in-flight one needs no second grace.
                    if torrent
                        .stats()
                        .live
                        .is_some_and(|s| s.snapshot.fetched_bytes != 0)
                    {
                        return None;
                    }
                }
                discover.await
            };
            tokio::select! {
                biased;
                result = &mut read => result?,
                peers = stalled => {
                    // Append to the same deduplicating queue. The active read,
                    // verified pieces, connection stats and quota stay intact.
                    if let Some(peers) = peers && let Some(live) = torrent.live() {
                        for address in peers {
                            if !dual_stack::public_peer(address)
                                && !(cfg!(test) && address.ip().is_loopback() && address.port() != 0)
                            {
                                continue;
                            }
                            if live.add_peer_if_not_seen(address).is_err() {
                                // A closing queue must not replace prepare's error.
                                break;
                            }
                        }
                    }
                    read.await?;
                }
            }
            Ok(torrent.clone())
        }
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
            result.push(SocketAddr::new(ip, port));
        }
    }
    ensure!(found, "BT Tracker 没有返回列表");
    Ok(crate::dual_stack::balanced(result, MAX_PEERS))
}

#[test]
fn compact_keeps_ipv6_when_the_ipv4_list_is_already_full() -> Result<()> {
    let mut reply = format!("d5:peers{}:", MAX_PEERS * 6).into_bytes();
    for port in 1..=MAX_PEERS as u16 {
        reply.extend_from_slice(&[8, 8, 8, 8]);
        reply.extend_from_slice(&port.to_be_bytes());
    }
    reply.extend_from_slice(b"6:peers618:");
    reply.extend_from_slice(&"2606:4700:4700::1111".parse::<Ipv6Addr>()?.octets());
    reply.extend_from_slice(&9000u16.to_be_bytes());
    reply.push(b'e');
    let peers = compact(&reply)?;
    assert_eq!(peers.len(), MAX_PEERS);
    assert!(peers.iter().any(SocketAddr::is_ipv6));
    assert!(compact(b"d5:peers0:6:peers61:xe").is_err());
    Ok(())
}
