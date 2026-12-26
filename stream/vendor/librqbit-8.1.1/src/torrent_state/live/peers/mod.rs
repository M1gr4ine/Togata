use std::{collections::HashSet, net::SocketAddr, sync::Arc};

use anyhow::Context;
use backoff::backoff::Backoff;
use dashmap::DashMap;
use librqbit_core::lengths::ValidPieceIndex;
use parking_lot::RwLock;
use peer_binary_protocol::{Message, Request};

use crate::{
    peer_connection::WriterRequest,
    session_stats::atomic::AtomicSessionStats,
    torrent_state::utils::{atomic_inc, TimedExistence},
    type_aliases::{PeerHandle, BF},
};

use self::stats::{atomic::AggregatePeerStatsAtomic, snapshot::AggregatePeerStats};

use super::peer::{LivePeerState, Peer, PeerRx, PeerState, PeerTx};

pub mod stats;

pub(crate) struct PeerStates {
    pub holepunch: parking_lot::Mutex<super::peer::holepunch::Swarm>,
    pub session_stats: Arc<AtomicSessionStats>,

    // This keeps track of live addresses we connected to, for PEX.
    pub live_outgoing_peers: RwLock<HashSet<PeerHandle>>,
    pub stats: AggregatePeerStatsAtomic,
    pub states: DashMap<PeerHandle, Peer>,
}

impl Drop for PeerStates {
    fn drop(&mut self) {
        for (_, p) in std::mem::take(&mut self.states).into_iter() {
            p.destroy(self);
        }
    }
}

impl PeerStates {
    pub fn stats(&self) -> AggregatePeerStats {
        AggregatePeerStats::from(&self.stats)
    }

    pub fn add_if_not_seen(&self, addr: SocketAddr, discovered: bool) -> Option<PeerHandle> {
        use dashmap::mapref::entry::Entry;
        match self.states.entry(addr) {
            Entry::Occupied(mut peer) => {
                peer.get_mut().discovered |= discovered;
                None
            }
            Entry::Vacant(vac) => {
                vac.insert(Peer::new_with_outgoing_address(addr, discovered));
                atomic_inc(&self.stats.queued);
                atomic_inc(&self.session_stats.peers.queued);

                atomic_inc(&self.stats.seen);
                atomic_inc(&self.session_stats.peers.seen);
                Some(addr)
            }
        }
    }
    pub fn with_peer<R>(&self, addr: PeerHandle, f: impl FnOnce(&Peer) -> R) -> Option<R> {
        self.states.get(&addr).map(|e| f(e.value()))
    }

    pub fn with_peer_mut<R>(
        &self,
        addr: PeerHandle,
        reason: &'static str,
        f: impl FnOnce(&mut Peer) -> R,
    ) -> Option<R> {
        use crate::torrent_state::utils::timeit;
        timeit(reason, || self.states.get_mut(&addr))
            .map(|e| f(TimedExistence::new(e, reason).value_mut()))
    }

    pub fn with_live<R>(&self, addr: PeerHandle, f: impl FnOnce(&LivePeerState) -> R) -> Option<R> {
        self.with_peer(addr, |peer| peer.get_live().map(f))
            .flatten()
    }

    pub fn with_live_mut<R>(
        &self,
        addr: PeerHandle,
        reason: &'static str,
        f: impl FnOnce(&mut LivePeerState) -> R,
    ) -> Option<R> {
        self.with_peer_mut(addr, reason, |peer| peer.get_live_mut().map(f))
            .flatten()
    }

    pub fn drop_peer(&self, handle: PeerHandle) -> Option<Peer> {
        let p = self.states.remove(&handle).map(|r| r.1)?;
        let s = p.get_state();
        self.stats.dec(s);
        self.session_stats.peers.dec(s);

        Some(p)
    }

    pub fn is_peer_interested(&self, handle: PeerHandle) -> bool {
        self.with_live(handle, |live| live.peer_interested)
            .unwrap_or(false)
    }

    pub fn mark_peer_interested(&self, handle: PeerHandle, is_interested: bool) -> Option<bool> {
        self.with_live_mut(handle, "mark_peer_interested", |live| {
            let prev = live.peer_interested;
            live.peer_interested = is_interested;
            prev
        })
    }

    pub fn update_bitfield(&self, handle: PeerHandle, bitfield: BF) -> Option<()> {
        self.with_live_mut(handle, "update_bitfield", |live| {
            live.bitfield = bitfield;
        })
    }

    // Snapshot one shard at a time. Never acquire a second DashMap guard
    // while iterating or hold a guard while sending to the connection queue.
    pub(super) fn requeue_verified(&self, limit: usize) -> Vec<SocketAddr> {
        use std::{cmp::Reverse, sync::atomic::Ordering::Relaxed};

        fn eligible(p: &Peer) -> bool {
            !p.rejected
                && p.punch.is_none()
                && p.outgoing_address == Some(p.addr)
                && matches!(p.get_state(), PeerState::Dead | PeerState::NotNeeded)
                && p.stats.counters.outgoing_connections.load(Relaxed) != 0
                && p.stats.counters.downloaded_and_checked_pieces.load(Relaxed) != 0
        }

        let mut candidates: Vec<_> = self.states.iter().filter_map(|entry| {
            let peer = entry.value();
            if !eligible(peer) {
                return None;
            }
            let counters = &peer.stats.counters;
            let rank = (
                counters.errors.load(Relaxed),
                Reverse(counters.downloaded_and_checked_bytes.load(Relaxed)),
                peer.addr,
            );
            Some((rank, counters.outgoing_connection_attempts.load(Relaxed), counters.clone()))
        }).collect();
        candidates.sort_unstable_by_key(|(rank, _, _)| *rank);
        let mut queued = Vec::new();
        for ((_, _, addr), attempt, counters) in candidates {
            if queued.len() == limit {
                break;
            }
            let claimed = self.with_peer_mut(addr, "recover_verified", |peer| {
                // The ordinary backoff, BEP 55 or an incoming connection may
                // have won. Do not reset backoff or replace its counters.
                if !Arc::ptr_eq(&peer.stats.counters, &counters)
                    || counters.outgoing_connection_attempts.load(Relaxed) != attempt
                    || !eligible(peer)
                {
                    return false;
                }
                peer.set_state(PeerState::Queued, self);
                true
            });
            if claimed == Some(true) {
                queued.push(addr);
            }
        }
        queued
    }

    pub fn mark_peer_connecting(&self, h: PeerHandle) -> anyhow::Result<(PeerRx, PeerTx)> {
        let rx = self
            .with_peer_mut(h, "mark_peer_connecting", |peer| {
                peer.idle_to_connecting(self).context("invalid peer state")
            })
            .context("peer not found in states")??;
        Ok(rx)
    }

    pub fn reset_peer_backoff(&self, handle: PeerHandle) {
        self.with_peer_mut(handle, "reset_peer_backoff", |p| {
            p.stats.backoff.reset();
        });
    }

    pub fn mark_peer_not_needed(&self, handle: PeerHandle) -> Option<PeerState> {
        let prev = self.with_peer_mut(handle, "mark_peer_not_needed", |peer| {
            peer.set_not_needed(self)
        })?;
        Some(prev)
    }

    pub(crate) fn on_steal(
        &self,
        from_peer: SocketAddr,
        to_peer: SocketAddr,
        stolen_idx: ValidPieceIndex,
    ) {
        self.with_peer(to_peer, |p| {
            atomic_inc(&p.stats.counters.times_i_stole);
        });
        self.with_peer(from_peer, |p| {
            atomic_inc(&p.stats.counters.times_stolen_from_me);
        });
        self.stats.inc_steals();
        self.session_stats.peers.inc_steals();

        self.cancel_piece_requests(from_peer, stolen_idx);
    }

    pub(crate) fn cancel_piece_requests(&self, from_peer: SocketAddr, stolen_idx: ValidPieceIndex) {
        self.with_live_mut(from_peer, "send_cancellations", |live| {
            let to_remove = live
                .inflight_requests
                .keys()
                .filter(|r| r.piece_index == stolen_idx)
                .copied()
                .collect::<Vec<_>>();
            for req in to_remove {
                live.inflight_requests.remove(&req);
                if live.cancelled_requests.len() == super::schedule::MAX_REQUESTS {
                    live.cancelled_requests.pop_front();
                }
                live.cancelled_requests.push_back(req);
                let _ = live
                    .tx
                    .send(WriterRequest::Message(Message::Cancel(Request {
                        index: stolen_idx.get(),
                        begin: req.offset,
                        length: req.size,
                    })));
            }
        });
    }
}
