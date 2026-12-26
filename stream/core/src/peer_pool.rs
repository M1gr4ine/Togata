//! Shared only while a foreground transfer owns a lease. Between transfers
//! keep a short-lived routing table, never the socket, tasks or peer store.
use crate::{Identity, RECENT, RECENT_AGE, RUNTIME, Recent, RecentSource, Transfer, dual_stack};
use anyhow::{Context, Result};
use librqbit::{
    ManagedTorrent,
    dht::{Dht, DhtBuilder, DhtConfig},
};
use std::{
    cmp::Reverse,
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex},
    time::{Duration, Instant},
};

const ROUTE_AGE: Duration = Duration::from_secs(90);
const MAX_SOURCES: usize = 8;
const MAX_VERIFIED: usize = 6;

#[derive(Default)]
struct State {
    generation: u64,
    running: Option<(Dht, usize)>,
    routes: Option<(Instant, DhtConfig)>,
}

#[derive(Default)]
struct Pool {
    state: Mutex<State>,
    // Serialize socket creation, without blocking synchronous network callbacks.
    starting: tokio::sync::Mutex<()>,
}

static DHT: LazyLock<Pool> = LazyLock::new(Pool::default);

pub(crate) struct Lease {
    pool: &'static Pool,
    generation: u64,
    handle: Option<Dht>,
}

impl Lease {
    pub(crate) fn generation(&self) -> u64 {
        self.generation
    }

    pub(crate) fn handle(&self) -> Option<Dht> {
        self.handle.clone()
    }
}

impl Pool {
    fn generation(&self) -> u64 {
        self.state.lock().unwrap().generation
    }

    fn invalidate(&self) {
        let mut state = self.state.lock().unwrap();
        state.generation = state.generation.wrapping_add(1);
        state.routes = None;
        if let Some((dht, _)) = state.running.take() {
            dht.cancellation_token().cancel();
        }
    }

    async fn acquire(
        &'static self,
        enabled: bool,
        build: impl AsyncFn(DhtConfig) -> Result<Dht>,
    ) -> Result<Lease> {
        if !enabled {
            return Ok(Lease {
                pool: self,
                generation: self.generation(),
                handle: None,
            });
        }

        let _start = self.starting.lock().await;
        loop {
            let (generation, config) = {
                let mut state = self.state.lock().unwrap();
                let generation = state.generation;
                if let Some((handle, users)) = &mut state.running {
                    *users += 1;
                    return Ok(Lease {
                        pool: self,
                        generation,
                        handle: Some(handle.clone()),
                    });
                }
                let config = state
                    .routes
                    .take()
                    .filter(|(expires, _)| *expires > Instant::now())
                    .map(|(_, config)| config)
                    .unwrap_or_default();
                (generation, config)
            };
            let handle = build(config).await.context("无法启动 BT 节点查找")?;
            let mut state = self.state.lock().unwrap();
            if state.generation != generation {
                // A network change raced the bind. Never publish that socket.
                handle.cancellation_token().cancel();
                continue;
            }
            state.running = Some((handle.clone(), 1));
            return Ok(Lease {
                pool: self,
                generation,
                handle: Some(handle),
            });
        }
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        let Some(handle) = &self.handle else { return };
        let pool = self.pool;
        let mut state = pool.state.lock().unwrap();
        let Some((active, users)) = &mut state.running else {
            return;
        };
        if !Arc::ptr_eq(active, handle) {
            return;
        }
        *users -= 1;
        if *users != 0 {
            return;
        }
        state.running = None;
        handle.cancellation_token().cancel();
        let routes = handle.clone_routing_table();
        if routes.len() == 0 {
            return;
        }
        let expires = Instant::now() + ROUTE_AGE;
        // The table is partitioned by our node ID. Preserve the pair only.
        state.routes = Some((
            expires,
            DhtConfig {
                peer_id: Some(routes.id()),
                routing_table: Some(routes),
                ..Default::default()
            },
        ));
        tokio::spawn(async move {
            tokio::time::sleep_until(expires.into()).await;
            let mut state = pool.state.lock().unwrap();
            if state.routes.as_ref().is_some_and(|(at, _)| *at == expires) {
                state.routes = None;
            }
        });
    }
}

pub(crate) async fn acquire(enabled: bool) -> Result<Lease> {
    DHT.acquire(enabled, DhtBuilder::with_config).await
}

pub(crate) fn generation() -> u64 {
    DHT.generation()
}

pub(crate) fn network_changed() {
    let mut recent = RECENT.lock().unwrap();
    DHT.invalidate();
    for entry in recent.values_mut() {
        entry.source.peers.clear();
    }
}

// Keep only endpoints that accepted an outbound connection and delivered
// verified data. Inbound source ports are not necessarily listening ports.
pub(crate) fn capture(transfer: &Transfer, torrent: &Arc<ManagedTorrent>) {
    if transfer.recent.lock().unwrap().is_none() {
        return;
    }
    let Some(live) = torrent.live() else { return };
    let mut verified = Vec::new();
    for (address, stats) in live.per_peer_stats_snapshot(Default::default()).peers {
        let counters = stats.counters;
        if counters.connections == 0 || counters.downloaded_and_checked_pieces == 0 {
            continue;
        }
        if let Ok(address) = address.parse()
            && dual_stack::public_peer(address)
        {
            let score = 1_000_000 * u64::from(counters.downloaded_and_checked_pieces)
                / counters.total_piece_download_ms.max(1)
                / (1 + u64::from(counters.errors));
            verified.push((Reverse(score), address));
        }
    }
    if verified.is_empty() {
        return;
    }
    verified.sort_unstable();
    if let Some((_, source)) = transfer.recent.lock().unwrap().as_mut() {
        let ranked = verified.into_iter().map(|(_, address)| address);
        source.peers = dual_stack::balanced(ranked.chain(source.peers.drain(..)), MAX_VERIFIED);
    }
}

fn insert(
    recent: &mut HashMap<Identity, Recent>,
    id: Identity,
    mut source: RecentSource,
    network: u64,
    now: Instant,
) -> Option<Instant> {
    if source.network != network {
        return None;
    }
    recent.retain(|_, entry| entry.expires > now);
    let mut expires = now + RECENT_AGE;
    source.peers = dual_stack::balanced(source.peers, MAX_VERIFIED);
    if let Some(old) = recent.get(&id)
        && old.source.network == network
        && source.peers.len() < MAX_VERIFIED
    {
        let fresh = source.peers.len();
        source.peers = dual_stack::balanced(
            source
                .peers
                .into_iter()
                .chain(old.source.peers.iter().copied()),
            MAX_VERIFIED,
        );
        // Reopening a swarm must not extend the lifetime of unconfirmed peers.
        if source.peers.len() > fresh {
            expires = old.expires;
        }
    }
    recent.insert(id, Recent { source, expires });
    if recent.len() > MAX_SOURCES
        && let Some(oldest) = recent
            .iter()
            .min_by_key(|(_, entry)| entry.expires)
            .map(|(&id, _)| id)
    {
        recent.remove(&oldest);
    }
    Some(expires)
}

pub(crate) fn remember(id: Identity, source: RecentSource) {
    let mut recent = RECENT.lock().unwrap();
    let Some(expires) = insert(&mut recent, id, source, generation(), Instant::now()) else {
        return;
    };
    RUNTIME.spawn(async move {
        tokio::time::sleep_until(expires.into()).await;
        let mut recent = RECENT.lock().unwrap();
        if recent
            .get(&id)
            .is_some_and(|entry| entry.expires <= Instant::now())
        {
            recent.remove(&id);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use librqbit::dht::Id20;

    // No external interfaces, DNS lookups or bootstrap hosts in tests.
    async fn local(mut config: DhtConfig) -> Result<Dht> {
        config.listen_addr = Some("127.0.0.1:0".parse()?);
        config.bootstrap_addrs = Some(Vec::new());
        DhtBuilder::with_config(config).await
    }

    #[tokio::test]
    async fn share_workers_only_while_active_then_reopen_from_routes() -> Result<()> {
        static POOL: LazyLock<Pool> = LazyLock::new(Pool::default);
        assert!(POOL.acquire(false, local).await?.handle().is_none());
        let seed = local(DhtConfig::default()).await?;
        let mut routes = seed.clone_routing_table();
        seed.cancellation_token().cancel();
        routes.add_node(Id20::new([3; 20]), "127.0.0.1:12345".parse()?);
        let id = routes.id();
        POOL.state.lock().unwrap().routes = Some((
            Instant::now() + ROUTE_AGE,
            DhtConfig {
                peer_id: Some(id),
                routing_table: Some(routes),
                ..Default::default()
            },
        ));
        // A silent loopback bootstrap peer keeps the worker alive. Observe
        // its actual send and release of the socket, not just a token flag.
        let sink = tokio::net::UdpSocket::bind("127.0.0.1:0").await?;
        let build = async |mut config: DhtConfig| {
            config.listen_addr = Some("127.0.0.1:0".parse()?);
            config.bootstrap_addrs = Some(vec![sink.local_addr()?.to_string()]);
            DhtBuilder::with_config(config).await
        };
        let (a, b) = tokio::join!(POOL.acquire(true, build), POOL.acquire(true, build));
        let (a, b) = (a?, b?);
        let handle = a.handle().unwrap();
        assert!(Arc::ptr_eq(&handle, &b.handle().unwrap()));
        drop(a);
        assert!(!handle.cancellation_token().is_cancelled());
        let limit = Duration::from_secs(3);
        let mut packet = [0u8; 1500];
        let (_, origin) = tokio::time::timeout(limit, sink.recv_from(&mut packet)).await??;
        assert_eq!(origin, handle.listen_addr());
        drop(b);
        assert!(handle.cancellation_token().is_cancelled());
        tokio::time::timeout(limit, async {
            while tokio::net::UdpSocket::bind(origin).await.is_err() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await?;
        let resumed = POOL.acquire(true, local).await?;
        let next = resumed.handle().unwrap();
        assert!(!Arc::ptr_eq(&handle, &next));
        assert_eq!(next.stats().id, id);
        assert_eq!(next.stats().routing_table_size, 1);
        POOL.invalidate();
        assert!(next.cancellation_token().is_cancelled());
        let fresh = POOL.acquire(true, local).await?;
        assert_ne!(resumed.generation(), fresh.generation());
        drop(resumed);
        let handle = fresh.handle().unwrap();
        assert!(!handle.cancellation_token().is_cancelled());
        assert_eq!(handle.stats().routing_table_size, 0);
        drop(fresh);
        assert!(handle.cancellation_token().is_cancelled());
        Ok(())
    }

    #[tokio::test]
    async fn changing_network_while_binding_discards_the_first_worker() -> Result<()> {
        static POOL: LazyLock<Pool> = LazyLock::new(Pool::default);
        let old = std::sync::OnceLock::new();
        let lease = POOL
            .acquire(true, async |config| {
                let dht = local(config).await?;
                if old.set(dht.clone()).is_ok() {
                    POOL.invalidate();
                }
                Ok(dht)
            })
            .await?;
        assert!(old.get().unwrap().cancellation_token().is_cancelled());
        assert_eq!(lease.generation(), POOL.generation());
        assert!(!lease.handle().unwrap().cancellation_token().is_cancelled());
        Ok(())
    }

    #[test]
    fn reuse_respects_full_identity_network_and_original_expiry() {
        let mut cache = HashMap::new();
        let v1 = Identity::V1(Id20::new([1; 20]));
        let v2 = Identity::V2 {
            hash: [1; 32],
            v1: None,
        };
        let a = "8.8.8.8:1101".parse().unwrap();
        let b = "8.8.8.8:1102".parse().unwrap();
        let source = |network, peers| RecentSource {
            network,
            metadata: vec![],
            peers,
        };
        let start = Instant::now();
        let private = "127.0.0.1:1".parse().unwrap();
        insert(&mut cache, v1, source(1, vec![a, private, a]), 1, start);
        insert(&mut cache, v2, source(1, vec![b]), 1, start);
        assert_eq!(cache[&v1].source.peers, [a]);
        assert_eq!(cache[&v2].source.peers, [b]);
        let later = start + Duration::from_secs(1);
        insert(&mut cache, v1, source(1, vec![b]), 1, later);
        assert_eq!(cache[&v1].source.peers, [b, a]);
        assert_eq!(cache[&v1].expires, start + RECENT_AGE);
        insert(&mut cache, v1, source(2, vec![b]), 2, later);
        assert!(insert(&mut cache, v1, source(1, vec![a]), 2, later).is_none());
        assert_eq!(cache[&v1].source.peers, [b]);
        insert(&mut cache, v1, source(2, vec![a]), 2, later + RECENT_AGE);
        assert_eq!(cache[&v1].source.peers, [a]);
        assert!(!cache.contains_key(&v2));
    }
}
