use std::{
    collections::VecDeque,
    io::SeekFrom,
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc,
    },
    task::{Poll, Waker},
    time::{Duration, Instant},
};

use anyhow::Context;
use dashmap::DashMap;

use librqbit_core::lengths::{CurrentPiece, Lengths, ValidPieceIndex};
use tokio::io::{AsyncRead, AsyncSeek};
use tracing::{debug, trace};

use crate::{
    file_info::FileInfo, spawn_utils::BlockingSpawner, storage::TorrentStorage, ManagedTorrent,
};

use super::{live::schedule, ManagedTorrentHandle, TorrentMetadata};

type StreamId = usize;

struct StreamState {
    file_id: usize,
    file_len: u64,
    file_abs_offset: u64,
    position: u64,
    waker: Option<Waker>,
    demand: schedule::Rate,
    probe: bool,
}

impl StreamState {
    fn current_piece(&self, lengths: &Lengths) -> Option<CurrentPiece> {
        if self.position >= self.file_len {
            return None;
        }
        lengths.compute_current_piece(self.position, self.file_abs_offset)
    }

    fn window(&self, lengths: &Lengths, now: Instant, supply: u64) -> std::ops::Range<u32> {
        let bytes = schedule::lookahead(
            self.demand.current(now),
            supply,
            lengths.default_piece_length() as u64,
            self.probe,
        );
        lengths.iter_pieces_within_offset(
            self.file_abs_offset + self.position,
            bytes.min(self.file_len - self.position),
        )
    }
}

#[derive(Default)]
pub(crate) struct TorrentStreams {
    next_stream_id: AtomicUsize,
    streams: DashMap<StreamId, StreamState>,
    seek_epoch: AtomicUsize,
    verified: parking_lot::Mutex<schedule::Rate>,
    // Cover the short interval between the container check and the first
    // player range. Never pin a second cursor alongside an actual reader.
    startup: parking_lot::Mutex<Option<(Instant, std::ops::Range<u32>)>>,
}

impl TorrentStreams {
    fn next_id(&self) -> usize {
        let id = self.next_stream_id.fetch_add(1, Ordering::AcqRel);
        if id != 0 {
            self.startup.lock().take();
        }
        id
    }

    fn register_waker(&self, stream_id: StreamId, waker: Waker) -> bool {
        if let Some(mut s) = self.streams.get_mut(&stream_id) {
            return s.waker.replace(waker).is_none();
        }
        false
    }

    pub(crate) fn seek_epoch(&self) -> usize {
        self.seek_epoch.load(Ordering::Acquire)
    }

    // Snapshot ranges, not a list of potentially thousands of pieces. No
    // stream or rate lock survives a return to the peer scheduler.
    pub(crate) fn windows(&self, lengths: &Lengths) -> Vec<std::ops::Range<u32>> {
        let now = Instant::now();
        let supply = self.verified.lock().current(now);
        let mut windows: Vec<_> = self.streams.iter().map(|s| s.window(lengths, now, supply)).collect();
        if windows.is_empty() && self.next_stream_id.load(Ordering::Acquire) == 1 {
            let mut startup = self.startup.lock();
            if let Some((until, window)) = startup.as_ref() {
                if now < *until {
                    windows.push(window.clone());
                } else {
                    startup.take();
                }
            }
        }
        windows
    }

    // Togata: follow the actual cursor, never pin torrent piece zero. A file
    // may start halfway through a later piece. Blocked readers go first.
    pub(crate) fn current_pieces(&self, lengths: &Lengths) -> Vec<ValidPieceIndex> {
        let mut pieces = Vec::new();
        for stream in self.streams.iter() {
            if let Some(piece) = stream.current_piece(lengths) {
                pieces.push((stream.waker.is_none(), piece.id));
            }
        }
        pieces.sort_by_key(|p| p.0);
        pieces.into_iter().map(|p| p.1).collect()
    }

    // Interleave lookahead from each active stream.
    pub(crate) fn iter_next_pieces<'a>(
        &'a self,
        lengths: &'a Lengths,
    ) -> impl Iterator<Item = ValidPieceIndex> + 'a {
        struct Interleave<I> {
            all: VecDeque<I>,
        }

        impl<I: Iterator<Item = ValidPieceIndex>> Iterator for Interleave<I> {
            type Item = ValidPieceIndex;

            fn next(&mut self) -> Option<Self::Item> {
                while let Some(mut it) = self.all.pop_front() {
                    if let Some(piece) = it.next() {
                        self.all.push_back(it);
                        return Some(piece);
                    }
                }
                None
            }
        }

        let mut all: Vec<_> = self.windows(lengths).into_iter()
            .map(|range| range.filter_map(|i| lengths.validate_piece_index(i)))
            .collect();

        // Shuffle to decrease determinism and make queueing fairer.
        use rand::seq::SliceRandom;
        all.shuffle(&mut rand::rng());

        Interleave { all: all.into() }
    }

    pub(crate) fn wake_streams_on_piece_completed(
        &self,
        piece_id: ValidPieceIndex,
        lengths: &Lengths,
    ) {
        self.verified.lock().add(Instant::now(), lengths.piece_length(piece_id) as u64);
        for mut w in self.streams.iter_mut() {
            if w.value().current_piece(lengths).map(|p| p.id) == Some(piece_id) {
                if let Some(waker) = w.value_mut().waker.take() {
                    trace!(
                        stream_id = *w.key(),
                        piece_id = piece_id.get(),
                        "waking stream"
                    );
                    waker.wake();
                }
            }
        }
    }

    fn drop_stream(&self, stream_id: StreamId) -> Option<StreamState> {
        trace!(stream_id, "dropping stream");
        self.streams.remove(&stream_id).map(|s| s.1)
    }

    pub(crate) fn streamed_file_ids(&self) -> impl Iterator<Item = usize> + '_ {
        self.streams.iter().map(|s| s.value().file_id)
    }
}

pub struct FileStream {
    quota_stop: crate::peer_quota::QuotaWatch,
    torrent: ManagedTorrentHandle,
    metadata: Arc<TorrentMetadata>,
    streams: Arc<TorrentStreams>,
    stream_id: usize,
    file_id: usize,
    position: u64,

    // file params
    file_len: u64,
    file_torrent_abs_offset: u64,

    spawner: BlockingSpawner,
}

macro_rules! map_io_err {
    ($e:expr) => {
        $e.map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))
    };
}

macro_rules! poll_try_io {
    ($e:expr) => {{
        let e = map_io_err!($e);
        match e {
            Ok(r) => r,
            Err(e) => {
                debug!("stream error {e:#}");
                return Poll::Ready(Err(e));
            }
        }
    }};
}

impl AsyncRead for FileStream {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        tbuf: &mut tokio::io::ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        // A pending file read must not outlive a probe whose peers were stopped.
        self.quota_stop.check(cx)?;
        // if the file is over, return 0
        if self.position == self.file_len {
            trace!(
                stream_id = self.stream_id,
                file_id = self.file_id,
                "stream completed, EOF"
            );
            return Poll::Ready(Ok(()));
        }

        let current = poll_try_io!(self
            .metadata
            .lengths
            .compute_current_piece(self.position, self.file_torrent_abs_offset)
            .context("invalid position"));

        // if the piece is not there, register to wake when it is
        // check if we have the piece for real
        let (have, blocked) = poll_try_io!(self.torrent.with_chunk_tracker(|ct| {
            let have = ct.get_have_pieces().as_slice()[current.id.get() as usize];
            let blocked = !have && self.streams.register_waker(self.stream_id, cx.waker().clone());
            (have, blocked)
        }));
        if !have {
            if blocked {
                self.wake_requesters();
            }
            trace!(stream_id = self.stream_id, file_id = self.file_id, piece_id = %current.id, "poll pending, not have");
            return Poll::Pending;
        }

        // actually stream the piece
        let buf = tbuf.initialize_unfilled();
        let file_remaining = self.file_len - self.position;
        let bytes_to_read: usize = poll_try_io!((buf.len() as u64)
            .min(current.piece_remaining as u64)
            .min(file_remaining)
            .try_into());

        let buf = &mut buf[..bytes_to_read];
        trace!(
            buflen = buf.len(),
            stream_id = self.stream_id,
            file_id = self.file_id,
            "will write bytes"
        );

        poll_try_io!(poll_try_io!(self.spawner.spawn_block_in_place(|| {
            self.torrent.with_storage_and_file(
                self.file_id,
                |files, _fi| {
                    files.pread_exact(self.file_id, self.position, buf)?;
                    Ok::<_, anyhow::Error>(())
                },
                &self.metadata,
            )
        })));

        self.as_mut().advance(bytes_to_read as u64);
        tbuf.advance(bytes_to_read);

        Poll::Ready(Ok(()))
    }
}

impl AsyncSeek for FileStream {
    fn start_seek(
        mut self: std::pin::Pin<&mut Self>,
        position: std::io::SeekFrom,
    ) -> std::io::Result<()> {
        let end_i64 = map_io_err!(TryInto::<i64>::try_into(self.file_len))?;
        let new_pos: i64 = match position {
            SeekFrom::Start(s) => map_io_err!(s.try_into())?,
            SeekFrom::End(e) => map_io_err!(TryInto::<i64>::try_into(self.file_len))? + e,
            SeekFrom::Current(o) => map_io_err!(TryInto::<i64>::try_into(self.position))? + o,
        };

        if new_pos < 0 || new_pos > end_i64 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                anyhow::anyhow!("invalid seek"),
            ));
        }

        let pos = map_io_err!(new_pos.try_into())?;
        self.position = pos;
        {
            let mut state = self.streams.streams.get_mut(&self.stream_id).unwrap();
            state.position = pos;
            state.waker = None;
            state.demand = Default::default();
        }
        self.streams.seek_epoch.fetch_add(1, Ordering::Release);
        self.wake_requesters();
        trace!(stream_id = self.stream_id, position = self.position, "seek");
        Ok(())
    }

    fn poll_complete(
        self: std::pin::Pin<&mut Self>,
        _cx: &mut std::task::Context<'_>,
    ) -> Poll<std::io::Result<u64>> {
        Poll::Ready(Ok(self.position))
    }
}

impl Drop for FileStream {
    fn drop(&mut self) {
        if let Some(state) = self.streams.drop_stream(self.stream_id) {
            if self.stream_id == 0 && !state.probe && (1..=8192).contains(&self.position)
                && self.position < self.file_len {
                let range = self.metadata.lengths.iter_pieces_within_offset(
                    self.file_torrent_abs_offset + self.position,
                    (self.file_len - self.position).min(8 * 1024 * 1024),
                );
                let mut startup = self.streams.startup.lock();
                if self.streams.next_stream_id.load(Ordering::Acquire) == 1 {
                    *startup = Some((Instant::now() + Duration::from_secs(3), range));
                    drop(startup);
                    self.wake_requesters();
                }
            }
        }
        // HTTP seek can open the new range before dropping the old one.
        // Re-evaluate obsolete reservations once the old reader is gone.
        if !self.streams.streams.is_empty() {
            self.streams.seek_epoch.fetch_add(1, Ordering::Release);
            self.wake_requesters();
        }
    }
}

impl ManagedTorrent {
    /// Togata: synchronously read cached, verified bytes without registering a
    /// stream or requesting missing data. Offsets are file-relative. Reads stop
    /// at the first piece or file boundary. Run on a blocking I/O worker.
    pub fn read_verified_at(
        &self,
        file_id: usize,
        offset: u64,
        dst: &mut [u8],
    ) -> anyhow::Result<usize> {
        if let Some(q) = &self.shared.connector.quota {
            q.check()?;
        }
        let metadata = self.metadata.load();
        let metadata = metadata.as_ref().context("torrent metadata is not resolved")?;
        let file = metadata.file_infos.get(file_id).context("invalid file")?;
        anyhow::ensure!(offset < file.len, "offset outside file");
        let absolute = file.offset_in_torrent.checked_add(offset).context("file offset overflow")?;
        let current = metadata
            .lengths
            .compute_current_piece(absolute, 0)
            .context("invalid piece position")?;
        let n = dst
            .len()
            .min(current.piece_remaining as usize)
            .min(usize::try_from(file.len - offset).unwrap_or(usize::MAX));

        // Hold the storage generation and the verified piece through pread.
        // The scheduler lock itself must not be held during disk I/O.
        self.with_state(|state| {
            let _pin;
            let (files, verified) = match state {
                crate::ManagedTorrentState::Paused(p) => {
                    (&p.files, p.chunk_tracker.is_piece_have(current.id))
                }
                crate::ManagedTorrentState::Live(l) => {
                    _pin = l.pin_verified_piece(current.id)?;
                    (&l.files, true)
                }
                _ => anyhow::bail!("torrent storage is not ready"),
            };
            anyhow::ensure!(verified, "piece not verified");
            // A short/erroring storage read must leave the caller's buffer intact.
            let mut bytes = vec![0; n];
            files.pread_exact(file_id, offset, &mut bytes)?;
            if let Some(q) = &self.shared.connector.quota {
                q.check()?;
            }
            dst[..n].copy_from_slice(&bytes);
            Ok(n)
        })
    }

    fn with_storage_and_file<F, R>(
        &self,
        file_id: usize,
        f: F,
        metadata: &TorrentMetadata,
    ) -> anyhow::Result<R>
    where
        F: FnOnce(&dyn TorrentStorage, &FileInfo) -> R,
    {
        self.with_state(|s| {
            let files = match s {
                crate::ManagedTorrentState::Paused(p) => &*p.files,
                crate::ManagedTorrentState::Live(l) => &*l.files,
                s => anyhow::bail!("with_storage_and_file: invalid state: {}", s.name()),
            };
            let fi = metadata.file_infos.get(file_id).context("invalid file")?;
            Ok(f(files, fi))
        })
    }

    fn streams(&self) -> anyhow::Result<Arc<TorrentStreams>> {
        self.with_state(|s| match s {
            crate::ManagedTorrentState::Paused(p) => Ok(p.streams.clone()),
            crate::ManagedTorrentState::Live(l) => Ok(l.streams.clone()),
            s => anyhow::bail!("streams: invalid state {}", s.name()),
        })
    }

    fn maybe_reconnect_needed_peers_for_file(&self, file_id: usize) -> bool {
        // If we have the full file, don't bother.
        if self.is_file_finished(file_id) {
            return false;
        }
        self.with_state(|state| {
            if let crate::ManagedTorrentState::Live(l) = &state {
                l.reconnect_all_not_needed_peers();
            }
        });
        true
    }

    fn is_file_finished(&self, file_id: usize) -> bool {
        let metadata = self.metadata.load();
        let metadata = match metadata.as_ref() {
            Some(r) => r,
            None => return false,
        };
        // TODO: would be nice to remove locking
        self.with_chunk_tracker(|ct| ct.is_file_finished(&metadata.file_infos[file_id]))
            .unwrap_or(false)
    }

    pub fn stream(self: Arc<Self>, file_id: usize) -> anyhow::Result<FileStream> {
        let metadata = self
            .metadata
            .load_full()
            .context("torrent metadata is not resolved")?;
        let (fd_len, fd_offset) = self.with_storage_and_file(
            file_id,
            |_fd, fi| (fi.len, fi.offset_in_torrent),
            &metadata,
        )?;
        let streams = self.streams()?;
        let s = FileStream {
            quota_stop: crate::peer_quota::QuotaWatch::new(self.shared.connector.quota.as_ref()),
            stream_id: streams.next_id(),
            streams: streams.clone(),
            file_id,
            position: 0,

            file_len: fd_len,
            file_torrent_abs_offset: fd_offset,
            torrent: self,
            spawner: BlockingSpawner::default(),
            metadata,
        };
        s.torrent.maybe_reconnect_needed_peers_for_file(file_id);
        streams.streams.insert(
            s.stream_id,
            StreamState {
                file_id,
                position: 0,
                waker: None,
                demand: Default::default(),
                probe: s.torrent.shared.connector.quota.is_some(),
                file_len: fd_len,
                file_abs_offset: fd_offset,
            },
        );
        if let Some(live) = s.torrent.live() {
            live.new_pieces_notify.notify_waiters();
        }

        debug!(stream_id = s.stream_id, file_id, "started stream");

        Ok(s)
    }
}

impl FileStream {
    pub fn position(&self) -> u64 {
        self.position
    }

    fn advance(&mut self, diff: u64) {
        let old_pos = self.position;
        self.position += diff;
        {
            let mut state = self.streams.streams.get_mut(&self.stream_id).unwrap();
            state.position = self.position;
            state.waker = None;
            state.demand.add(Instant::now(), diff);
        }
        // A bounded prefetch window must move even if all peers are asleep.
        // Coalesce small reads instead of waking the swarm on every read.
        if old_pos / (512 * 1024) != self.position / (512 * 1024) {
            self.wake_requesters();
        }
    }

    fn wake_requesters(&self) {
        if let Some(live) = self.torrent.live() {
            live.new_pieces_notify.notify_waiters();
        }
    }

    pub fn len(&self) -> u64 {
        self.file_len
    }
}
