//! V1 mirror requests live only as long as the header read or decoder GET.
//! All bytes still reach the player through the verified librqbit stream.
use crate::{Transfer, webseed::WebSeeds};
use futures_util::{StreamExt, stream::FuturesUnordered};
use librqbit::{ManagedTorrent, TorrentMetadata};
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Duration,
};
use tokio::{sync::watch, time::Instant};
use tokio_util::sync::CancellationToken;

const PARALLEL: usize = 4;
const AHEAD: u64 = 8 << 20;
const MAX_PIECES: usize = 48;
const RETRY: Duration = Duration::from_secs(2);

pub(super) struct Window(Option<(watch::Sender<u64>, CancellationToken)>);

impl Window {
    pub(super) fn advance(&self, offset: u64) {
        if let Some((cursor, _)) = &self.0 {
            cursor.send_replace(offset);
        }
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        if let Some((_, stop)) = &self.0 {
            stop.cancel();
        }
    }
}

pub(super) fn start(
    transfer: &Transfer,
    torrent: &Arc<ManagedTorrent>,
    file: usize,
    start: u64,
    len: u64,
    cancel: &CancellationToken,
) -> Window {
    if transfer.quota.is_some() || cancel.is_cancelled() || len == 0 {
        return Window(None);
    }
    let Some(seeds) = transfer.webseed.get() else {
        return Window(None);
    };
    let Ok(metadata) = torrent.with_metadata(|m| m.clone()) else {
        return Window(None);
    };
    let Some(video) = metadata.file_infos.get(file) else {
        return Window(None);
    };
    if video.attrs.padding || start >= video.len || len > video.len - start {
        return Window(None);
    }
    let (tx, rx) = watch::channel(start);
    let stop = cancel.child_token();
    let reader = Reader {
        torrent: torrent.clone(),
        seeds: seeds.clone(),
        base: video.offset_in_torrent,
        end: start + len,
        metadata,
        stop: stop.clone(),
    };
    tokio::spawn(reader.run(rx));
    Window(Some((tx, stop)))
}

struct Reader {
    torrent: Arc<ManagedTorrent>,
    seeds: Arc<WebSeeds>,
    metadata: Arc<TorrentMetadata>,
    base: u64,
    end: u64,
    stop: CancellationToken,
}

impl Reader {
    async fn run(self, mut cursor: watch::Receiver<u64>) {
        let Some(live) = self.torrent.live() else {
            return;
        };
        let lengths = self.metadata.lengths;
        // Bound memory even for torrents with 64 MiB pieces. For tiny pieces
        // bound the scan as well, independently of the remaining GET size.
        let parallel = PARALLEL.min((64 << 20) / lengths.default_piece_length() as usize);
        let mut jobs = FuturesUnordered::new();
        let mut active = HashSet::new();
        let mut retry = HashMap::new();
        let mut previous = None;
        loop {
            let position = *cursor.borrow_and_update();
            if position >= self.end || self.stop.is_cancelled() {
                return;
            }
            let range = lengths.iter_pieces_within_offset(
                self.base + position,
                (self.end - position).min(AHEAD),
            );
            let now = Instant::now();
            retry.retain(|index, until| range.contains(index) && *until > now);
            let first = range.start;
            if previous.replace(first) != Some(first) {
                // A speculative miss should not delay the decoder when it
                // reaches that piece. The source's own backoff still applies.
                retry.remove(&first);
            }
            for index in range.take(MAX_PIECES) {
                if active.len() >= parallel {
                    break;
                }
                if !active.contains(&index)
                    && !retry.contains_key(&index)
                    && live.webseed_candidate(index, index - first)
                {
                    active.insert(index);
                    jobs.push(self.fetch(index));
                }
            }
            tokio::select! {
                biased;
                _ = self.stop.cancelled() => return,
                _ = live.webseed_stopped() => return,
                Some((index, done)) = jobs.next(), if !jobs.is_empty() => {
                    active.remove(&index);
                    if !done {
                        retry.insert(index, Instant::now() + RETRY);
                    }
                }
                changed = cursor.changed() => if changed.is_err() { return; },
                // Recheck reservations that a peer has given up or stalled on.
                _ = tokio::time::sleep(Duration::from_millis(300)) => {}
            }
        }
    }

    async fn fetch(&self, index: u32) -> (u32, bool) {
        let lengths = self.metadata.lengths;
        let Some(id) = lengths.validate_piece_index(index) else {
            return (index, false);
        };
        let Some(live) = self.torrent.live() else {
            return (index, false);
        };
        // Torrent size is validated at <= 16 TiB. Keep the signed prefix
        // when a subtitle and the beginning of the video share a piece.
        let offset = lengths.piece_offset(id) as i64 - self.base as i64;
        let len = lengths.piece_length(id) as usize;
        let request = self.seeds.fetch_piece(offset, len);
        tokio::pin!(request);
        let bytes = loop {
            tokio::select! {
                result = &mut request => match result {
                    Ok(bytes) => break bytes,
                    Err(_) => return (index, false),
                },
                _ = tokio::time::sleep(Duration::from_millis(150)) => {
                    if !live.webseed_needed(index, true) {
                        return (index, true);
                    }
                }
            }
        };
        let stop = self.stop.clone();
        let seeds = self.seeds.clone();
        let result = tokio::task::spawn_blocking(move || {
            live.inject_webseed_piece_with(index, &bytes, &stop, |len| seeds.accepted(len))
        })
        .await;
        if matches!(result, Ok(Ok(false))) {
            self.seeds.reject(offset.max(0) as u64);
        }
        (index, matches!(result, Ok(Ok(true))))
    }
}

#[cfg(test)]
mod tests;
