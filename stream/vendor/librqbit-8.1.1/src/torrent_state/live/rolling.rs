//! Togata's disposable playback cache. Charge a whole piece *before* any
//! writer starts, including failed, cancelled and partially received pieces.
//! This also bounds the file when many large pieces are in flight at once.

use std::collections::{HashMap, VecDeque};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Duration;

use anyhow::{ensure, Context};
use librqbit_core::lengths::ValidPieceIndex;
use parking_lot::{Mutex, RwLockReadGuard};
use tokio::{sync::Notify, time::Instant};

use super::{PeerHandler, TorrentStateLive, TorrentStateLocked};
use crate::peer_connection::RetiredUpload;
use crate::type_aliases::BF;

/// Lifetime is one connection, not one peer address. A reconnect has to
/// deliver a verified piece of its own before it may wait across a full buffer.
#[derive(Default)]
pub(super) struct PlaybackWatch {
    pub(super) verified: Arc<AtomicBool>,
    last_payload: Mutex<Option<Instant>>,
    batch_start: Mutex<Option<Instant>>,
    started: Notify,
}

impl PlaybackWatch {
    pub(super) fn request_started(&self) {
        *self.batch_start.lock() = Some(Instant::now());
        self.started.notify_one();
    }

    pub(super) fn received_payload(&self) {
        *self.last_payload.lock() = Some(Instant::now());
    }

    fn deadline(&self, start: Instant, active: Duration, idle: Duration, pending: bool) -> Instant {
        let progress = self.last_payload.lock().unwrap_or(start);
        let verified = self.verified.load(Ordering::Acquire);
        let expires = progress + if verified { idle } else { active };
        if !pending {
            return expires;
        }
        let batch = self.batch_start.lock().unwrap_or(start);
        expires.min(progress.max(batch) + active)
    }
}

impl PeerHandler {
    /// Only requested payload counts. Keepalives, HAVE, repeated unchokes,
    /// partial frames and unsolicited data must not extend a stalled request.
    pub(super) async fn monitor_playback(&self, active: Duration, idle: Duration) -> anyhow::Result<()> {
        let start = Instant::now();
        loop {
            let notified = self.playback.started.notified();
            let pending = self.state.peers.with_live(self.addr, |live| {
                !live.inflight_requests.is_empty()
            }).context("peer unavailable")?;
            let until = self.playback.deadline(start, active, idle, pending);
            ensure!(until > Instant::now(), "peer playback timeout");
            tokio::select! {
                _ = notified => (),
                _ = tokio::time::sleep_until(until) => (),
            }
        }
    }
}

pub(crate) struct RollingCache {
    file: usize,
    capacity: usize,
    order: VecDeque<ValidPieceIndex>,
    // False until the per-file and live byte counters have been published.
    // A peer drops its write protection shortly before that publication.
    resident: HashMap<ValidPieceIndex, bool>,
    // BitTorrent HAVE cannot be withdrawn. Remember only verified victims,
    // not abandoned reservations or bad pieces. One bit per torrent piece.
    retired: Option<BF>,
}

impl RollingCache {
    fn new(file: usize, budget: u64, piece: u32) -> Self {
        // Very small nonstandard pieces can land in distinct 16 KiB pages
        // after random seeks. Reserve at least one page for each such piece.
        let capacity = (budget / u64::from(piece.max(16 << 10))).max(2);
        Self {
            file,
            capacity: usize::try_from(capacity).unwrap_or(usize::MAX),
            order: VecDeque::new(),
            resident: HashMap::new(),
            retired: None,
        }
    }

    fn admit(&mut self, id: ValidPieceIndex) {
        if self.resident.insert(id, false).is_none() {
            self.order.push_back(id);
        }
    }

    pub(super) fn published(&mut self, id: ValidPieceIndex) {
        if let Some(ready) = self.resident.get_mut(&id) {
            *ready = true;
        }
    }

    pub(crate) fn was_retired(&self, id: ValidPieceIndex) -> bool {
        self.retired.as_ref().is_some_and(|bits| bits[id.get_usize()])
    }

    // Give near-future reads and a short rewind precedence over a far-away
    // background fill. Cursors themselves remain protected even under pressure.
    fn near(&self, id: ValidPieceIndex, cursors: &[ValidPieceIndex]) -> bool {
        cursors.iter().any(|cursor| {
            let i = id.get_usize();
            let pos = cursor.get_usize();
            i >= pos.saturating_sub(self.capacity / 8) && i <= pos.saturating_add(self.capacity / 4)
        })
    }
}

impl TorrentStateLive {
    pub(crate) fn pin_verified_piece(
        &self,
        id: ValidPieceIndex,
    ) -> anyhow::Result<RwLockReadGuard<'_, ()>> {
        let g = self.lock_read("pin_verified_piece");
        let chunks = g.get_chunks()?;
        if !chunks.is_piece_have(id) {
            if chunks.rolling.as_ref().is_some_and(|cache| cache.was_retired(id)) {
                return Err(RetiredUpload.into());
            }
            anyhow::bail!("piece not verified");
        }
        self.per_piece_locks[id.get_usize()]
            .try_read()
            .context("piece unavailable")
    }

    pub(super) fn still_verified(&self, id: ValidPieceIndex) -> bool {
        self.lock_read("queued_have")
            .get_chunks()
            .is_ok_and(|chunks| chunks.is_piece_have(id))
    }

    /// Called with the live write lock, before changing either the peer or
    /// HTTP reservation. Do not block on an I/O lock, or acquire a peer lock.
    pub(super) fn admit_rolling_piece(
        &self,
        locked: &mut TorrentStateLocked,
        id: ValidPieceIndex,
    ) -> anyhow::Result<bool> {
        if self.shared.connector.quota.is_some() {
            return Ok(true);
        }
        let Some((file, budget)) = self.files.rolling_cache() else {
            return Ok(true);
        };
        let files = &self.metadata.file_infos;
        let video = files.get(file).context("invalid cache file")?;
        ensure!(video.piece_range.contains(&id.get()), "outside cached file");
        let chunks = locked.chunks.as_mut().context("torrent paused")?;
        let cache = chunks.rolling.get_or_insert_with(|| {
            RollingCache::new(file, budget, self.lengths.default_piece_length())
        });
        ensure!(file == cache.file, "cache file changed");
        if cache.resident.contains_key(&id) {
            // Includes slow-peer takeovers and HTTP replacements.
            return Ok(true);
        }
        if cache.resident.len() < cache.capacity {
            cache.admit(id);
            return Ok(true);
        }

        let cursors = self.streams.current_pieces(&self.lengths);
        let urgent = cache.near(id, &cursors);
        let count = cache.order.len();
        // First pass spares the whole playback window. Only a request in the
        // window can displace a near piece if all other slots are pinned.
        for pass in 0..=usize::from(urgent) {
            for _ in 0..count {
                let cache = chunks.rolling.as_mut().unwrap();
                let old = *cache.order.front().unwrap();
                cache.order.rotate_left(1);
                if cursors.contains(&old)
                    || (pass == 0 && cache.near(old, &cursors))
                    || locked.inflight_pieces.contains_key(&old)
                {
                    continue;
                }
                let published = cache.resident[&old];
                if !published && chunks.is_piece_have(old) {
                    continue;
                }
                // A hash, a WebSeed writer, an upload, or an independent
                // cached-speech read can outlive its original reservation.
                let Some(_exclusive) = self.per_piece_locks[old.get_usize()].try_write() else {
                    continue;
                };
                let offset = self
                    .lengths
                    .piece_offset(old)
                    .saturating_sub(video.offset_in_torrent);
                let len = self.lengths.size_of_piece_in_file(
                    old.get(),
                    video.offset_in_torrent,
                    video.len,
                );
                if !self.files.try_discard_cache(file, offset, len)? {
                    return Ok(false);
                }
                let removed = chunks.retire_piece(old, files);
                self.stats.have_bytes.fetch_sub(removed, Ordering::Relaxed);
                locked.unflushed_bitv_bytes += removed;
                let cache = chunks.rolling.as_mut().unwrap();
                if removed != 0 {
                    let bits = cache.retired.get_or_insert_with(|| {
                        BF::from_boxed_slice(vec![0; self.lengths.piece_bitfield_bytes()].into_boxed_slice())
                    });
                    bits.set(old.get_usize(), true);
                }
                cache.order.pop_back();
                cache.resident.remove(&old);
                cache.admit(id);
                return Ok(true);
            }
        }
        Ok(false)
    }
}
