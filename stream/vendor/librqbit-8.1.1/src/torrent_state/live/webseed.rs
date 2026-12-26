//! Togata: accept only whole V1 pieces. A mirror does not reserve a piece
//! while fetching it, so a slow or corrupt response cannot stall the swarm.
use super::{RwLockWriteGuard, TorrentStateLive, ValidPieceIndex};
use anyhow::{ensure, Context, Result};
use sha1w::{ISha1, Sha1};
use std::{sync::atomic::Ordering, time::Duration};
use tokio_util::sync::CancellationToken;

impl TorrentStateLive {
    pub async fn webseed_stopped(&self) {
        self.cancellation_token.cancelled().await;
    }

    /// Query a single pending request, including after a peer wins a race.
    pub fn webseed_needed(&self, index: u32, cursor: bool) -> bool {
        self.webseed_candidate(index, if cursor { 0 } else { u32::MAX })
    }

    /// Race the cursor immediately. For the next small piece give peers
    /// their normal takeover grace first. Hedge at most one such gap and
    /// only if the initial owner has not delivered even one block.
    pub fn webseed_candidate(&self, index: u32, pieces_ahead: u32) -> bool {
        if self.shared.connector.quota.is_some() || self.cancellation_token.is_cancelled() {
            return false;
        }
        let Some(id) = self.lengths.validate_piece_index(index) else {
            return false;
        };
        let g = self.lock_read("webseed_needed");
        g.get_chunks().is_ok_and(|chunks| {
            chunks.get_selected_pieces()[id.get_usize()] && !chunks.is_piece_have(id)
        }) && (pieces_ahead == 0
            || g.inflight_pieces.get(&id).is_none_or(|p| {
                let early = pieces_ahead == 1
                    && self.lengths.piece_length(id) <= 1 << 20
                    && p.received == 0
                    && p.original.is_none();
                p.last_progress.elapsed() >= Duration::from_millis(if early { 700 } else { 1500 })
            }))
    }

    /// Run on a blocking worker. Only a bad response returns Ok(false).
    /// A verified winner (including an earlier peer) returns Ok(true).
    pub fn inject_webseed_piece(
        &self,
        index: u32,
        bytes: &[u8],
        cancel: &CancellationToken,
    ) -> Result<bool> {
        self.inject_webseed_piece_with(index, bytes, cancel, |_| {})
    }

    /// Report the full verified piece only if this submission published it.
    /// The caller's async task may already be gone when a blocking write
    /// completes, so report at publication, not on receipt of its result.
    pub fn inject_webseed_piece_with(
        &self,
        index: u32,
        bytes: &[u8],
        cancel: &CancellationToken,
        accepted: impl FnOnce(usize),
    ) -> Result<bool> {
        ensure!(self.shared.connector.quota.is_none(), "webseed disabled for probes");
        let id = self.lengths.try_validate_piece_index(index)?;
        let stopped = || cancel.is_cancelled() || self.cancellation_token.is_cancelled();
        ensure!(!stopped(), "webseed cancelled");
        if bytes.len() != self.lengths.piece_length(id) as usize {
            return Ok(false);
        }
        // Reject bad data before changing an in-flight peer reservation.
        let mut hash = Sha1::new();
        hash.update(bytes);
        if self.metadata.info.compare_hash(index, hash.finish()) != Some(true) {
            return Ok(false);
        }

        // Peer writers take a shared piece guard under the live lock. Never
        // wait for an exclusive guard there: a writer may need the live lock
        // to publish. Retry brief I/O contention without downloading again.
        let mut attempts = 0;
        let (pin, previous) = loop {
            let mut g = self.lock_write("claim_webseed_piece");
            ensure!(!stopped(), "webseed cancelled");
            let chunks = g.get_chunks()?;
            ensure!(chunks.get_selected_pieces()[id.get_usize()], "unselected piece");
            if chunks.is_piece_have(id) {
                return Ok(true);
            }
            if let Some(write) = self.per_piece_locks[id.get_usize()].try_write() {
                if self.admit_rolling_piece(&mut g, id)? {
                    let previous = g.inflight_pieces.remove(&id).map(|p| p.peer);
                    g.get_chunks_mut()?.reserve_needed_piece(id);
                    // Late peer replies can take a read guard but see no owner.
                    // The scheduler and eviction both require try_write().
                    break (RwLockWriteGuard::downgrade(write), previous);
                }
            }
            // Also retry when a temporary reader pins the last cache slot.
            // Release both locks before waiting on this blocking worker.
            drop(g);
            attempts += 1;
            ensure!(attempts < 40, "piece or cache busy");
            std::thread::sleep(Duration::from_millis(5));
        };
        if let Some(peer) = previous {
            // Outside the live lock. Keep the pin until publication so no
            // newer reservation for this peer can be cancelled by mistake.
            self.peers.cancel_piece_requests(peer, id);
        }

        let result = self.write_webseed_piece(id, bytes, stopped);
        if !matches!(result, Ok(true)) || stopped() {
            if let Ok(chunks) = self.lock_write("release_webseed_piece").get_chunks_mut() {
                chunks.mark_piece_broken_if_not_have(id);
            }
            drop(pin);
            self.new_pieces_notify.notify_waiters();
            ensure!(!stopped(), "webseed cancelled");
            if let Err(error) = result {
                self.on_fatal_error(error)?;
            }
            return Ok(false);
        }
        {
            let mut g = self.lock_write("publish_webseed_piece");
            g.get_chunks_mut()?.mark_piece_downloaded(id);
            let size = bytes.len() as u64;
            self.stats.downloaded_and_checked_bytes.fetch_add(size, Ordering::Release);
            self.stats.downloaded_and_checked_pieces.fetch_add(1, Ordering::Release);
            self.stats.have_bytes.fetch_add(size, Ordering::Relaxed);
        }
        drop(pin);
        // No locks held. Account before waking a reader which can immediately
        // replace this GET. A peer that published first returned above.
        accepted(bytes.len());
        // HTTP byte counts belong to the mirror, never to peer speed,
        // handshake diagnostics, peer reputation or the probe budget.
        self.on_piece_completed(id)?;
        self.transmit_haves(id);
        self.new_pieces_notify.notify_waiters();
        Ok(true)
    }

    fn write_webseed_piece(
        &self,
        id: ValidPieceIndex,
        bytes: &[u8],
        stopped: impl Fn() -> bool,
    ) -> Result<bool> {
        let start = self.lengths.piece_offset(id);
        let end = start.checked_add(bytes.len() as u64).context("invalid piece")?;
        for (file_id, file) in self.metadata.file_infos.iter().enumerate() {
            let from = file.offset_in_torrent.max(start);
            let to = (file.offset_in_torrent + file.len).min(end);
            if from >= to || file.attrs.padding {
                continue;
            }
            // The regular storage implementation performs the media scan,
            // and keeps non-video boundary data only in bounded memory.
            let part = &bytes[(from - start) as usize..(to - start) as usize];
            let mut offset = from - file.offset_in_torrent;
            for block in part.chunks(256 << 10) {
                ensure!(!stopped(), "webseed cancelled");
                self.files.pwrite_all(file_id, offset, block)?;
                offset += block.len() as u64;
            }
        }
        self.file_ops().check_piece(id)
    }
}
