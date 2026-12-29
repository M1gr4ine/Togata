use crate::safety::{MediaSafety, ScanBlock};
use anyhow::{Context, Result, ensure};
use librqbit::storage::{BoxStorageFactory, StorageFactory, StorageFactoryExt, TorrentStorage};
use librqbit::{ManagedTorrentShared, TorrentMetadata};
use std::{
    collections::{BTreeMap, HashMap},
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    ops::Range,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, TryLockError},
};

const PAGE_BYTES: usize = 16 << 10;
const MAX_PAGES: usize = (128 << 20) / PAGE_BYTES;
const VIDEO_BUDGET: u64 = 1 << 30;

/// A randomly named cache only for the selected film. Neighbouring files can
/// share hashed pieces with it; those boundary bytes stay in bounded memory.
#[derive(Clone)]
pub struct SelectedStorage {
    pub folder: PathBuf,
    pub video: usize,
    pub name: String,
    pub safety: Arc<MediaSafety>,
    pub declined: Arc<ScanBlock>,
}

impl StorageFactory for SelectedStorage {
    type Storage = PieceFile;

    fn create(&self, _: &ManagedTorrentShared, metadata: &TorrentMetadata) -> Result<PieceFile> {
        let video = metadata
            .file_infos
            .get(self.video)
            .context("BT 正片不存在")?;
        // Align slots to torrent pieces even when the movie starts mid-piece.
        // Pack tiny nonstandard pieces into one slot to bound mapping overhead.
        let piece = u64::from(metadata.lengths.default_piece_length());
        let block = if piece < PAGE_BYTES as u64 {
            piece * (PAGE_BYTES as u64 / piece)
        } else if piece.is_multiple_of(1 << 20) {
            1 << 20
        } else {
            piece
        };
        self.open_cache(
            metadata.file_infos.iter().map(|f| f.len).collect(),
            block,
            video.offset_in_torrent % block,
        )
    }

    fn clone_box(&self) -> BoxStorageFactory {
        self.clone().boxed()
    }
}

impl SelectedStorage {
    pub fn create_cache(&self, lengths: Vec<u64>) -> Result<PieceFile> {
        // Every valid V2 piece is a multiple of the leaf size, except the tail.
        self.open_cache(lengths, PAGE_BYTES as u64, 0)
    }

    fn open_cache(&self, lengths: Vec<u64>, block: u64, shift: u64) -> Result<PieceFile> {
        let length = *lengths.get(self.video).context("BT 正片不存在")?;
        ensure!(length.checked_add(shift).is_some(), "BT 正片长度越界");
        let file = tempfile::tempfile_in(&self.folder).context("无法创建 BT 临时缓存")?;
        Ok(PieceFile {
            config: self.clone(),
            cache: Mutex::new(Some(Cache::new(file, block, shift))),
            lengths,
            budget: VIDEO_BUDGET,
        })
    }
}

// A reused slot may still contain old bytes. Never read a hole or make an
// adjacent piece unreadable when only part of a slot is invalidated.
struct VideoBlock {
    physical: u64,
    written: Vec<Range<usize>>,
}

impl VideoBlock {
    fn mark(&mut self, mut span: Range<usize>) {
        let start = self.written.partition_point(|r| r.end < span.start);
        let end = self.written.partition_point(|r| r.start <= span.end);
        if start < end {
            span.start = span.start.min(self.written[start].start);
            span.end = span.end.max(self.written[end - 1].end);
        }
        self.written.splice(start..end, [span]);
    }

    fn discard(&mut self, span: Range<usize>) {
        let first = self.written.partition_point(|r| r.end <= span.start);
        let last = self.written.partition_point(|r| r.start < span.end);
        if first < last {
            let left = self.written[first].start..span.start;
            let right = span.end..self.written[last - 1].end;
            self.written.splice(
                first..last,
                [left, right].into_iter().filter(|r| !r.is_empty()),
            );
        }
    }
}

struct Cache {
    file: File,
    boundary: HashMap<(usize, u64), Box<Page>>,
    block: u64,
    shift: u64,
    blocks: BTreeMap<u64, VideoBlock>,
    free: Vec<u64>,
}

impl Cache {
    fn new(file: File, block: u64, shift: u64) -> Self {
        Self {
            file,
            block,
            shift,
            boundary: HashMap::new(),
            blocks: BTreeMap::new(),
            free: Vec::new(),
        }
    }

    fn video(
        &mut self,
        mut offset: u64,
        mut size: usize,
        writing: bool,
        mut io: impl FnMut(&mut File, usize) -> std::io::Result<()>,
    ) -> Result<()> {
        // Reuse physical slots on all platforms, including non-sparse NTFS,
        // exFAT and mobile filesystems without portable hole punching.
        offset += self.shift;
        while size != 0 {
            let key = offset / self.block;
            let start = (offset % self.block) as usize;
            let count = size.min(self.block as usize - start);
            let span = start..start + count;
            let block = if writing {
                let next = self.blocks.len() as u64;
                self.blocks.entry(key).or_insert_with(|| VideoBlock {
                    physical: self.free.pop().unwrap_or(next),
                    written: Vec::new(),
                })
            } else {
                let slot = self.blocks.get_mut(&key).context("BT 视频区间尚未写入")?;
                let index = slot.written.partition_point(|r| r.end <= start);
                ensure!(
                    slot.written
                        .get(index)
                        .is_some_and(|r| r.start <= start && r.end >= span.end),
                    "BT 视频区间尚未完整"
                );
                slot
            };
            let position = block.physical * self.block + start as u64;
            let result = self.file.seek(SeekFrom::Start(position)).and_then(|_| {
                let result = io(&mut self.file, count);
                if writing {
                    match &result {
                        Ok(()) => block.mark(span),
                        // A partial overwrite invalidates even previously readable bytes.
                        Err(_) => block.discard(span),
                    }
                }
                result
            });
            if writing && block.written.is_empty() {
                let block = self.blocks.remove(&key).unwrap();
                self.free.push(block.physical);
            }
            result?;
            offset += count as u64;
            size -= count;
        }
        Ok(())
    }

    fn discard(&mut self, offset: u64, len: u64) {
        if len == 0 {
            return;
        }
        let start = offset + self.shift;
        let end = start + len;
        let keys = start / self.block..=(end - 1) / self.block;
        // Only visit allocated blocks, even for a multi-terabyte sparse range.
        let size = self.block;
        for (_, block) in self.blocks.extract_if(keys, |key, block| {
            let base = key * size;
            let lo = start.saturating_sub(base) as usize;
            let hi = (end - base).min(size) as usize;
            block.discard(lo..hi);
            block.written.is_empty()
        }) {
            self.free.push(block.physical);
        }
    }
}

struct Page {
    bytes: [u8; PAGE_BYTES],
    written: [u8; PAGE_BYTES / 8],
}

pub struct PieceFile {
    config: SelectedStorage,
    cache: Mutex<Option<Cache>>,
    lengths: Vec<u64>,
    budget: u64,
}

impl PieceFile {
    fn check_range(&self, id: usize, offset: u64, len: u64) -> Result<()> {
        let length = *self.lengths.get(id).context("BT 文件不存在")?;
        ensure!(offset <= length && len <= length - offset, "BT 分片越界");
        Ok(())
    }

    /// The V2 owner holds its ready lock across invalidation and reads.
    pub(crate) fn discard_video(&self, offset: u64, len: u64) -> Result<()> {
        self.at(self.config.video, offset, len, |cache| {
            cache.discard(offset, len);
            Ok(())
        })
    }

    fn at<T>(
        &self,
        id: usize,
        offset: u64,
        bytes: u64,
        operation: impl FnOnce(&mut Cache) -> Result<T>,
    ) -> Result<T> {
        self.check_range(id, offset, bytes)?;
        let mut slot = self.cache.lock().unwrap();
        operation(slot.as_mut().context("BT 缓存已释放")?)
    }
}

impl TorrentStorage for PieceFile {
    fn rolling_cache(&self) -> Option<(usize, u64)> {
        Some((self.config.video, self.budget))
    }

    fn try_discard_cache(&self, id: usize, offset: u64, len: u64) -> Result<bool> {
        ensure!(id == self.config.video, "只能回收正片缓存");
        self.check_range(id, offset, len)?;
        let mut slot = match self.cache.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::WouldBlock) => return Ok(false),
            Err(TryLockError::Poisoned(_)) => anyhow::bail!("BT 缓存不可用"),
        };
        slot.as_mut().context("BT 缓存已释放")?.discard(offset, len);
        Ok(true)
    }

    fn init(&mut self, _: &ManagedTorrentShared, _: &TorrentMetadata) -> Result<()> {
        Ok(())
    }

    fn pread_exact(&self, id: usize, mut offset: u64, bytes: &mut [u8]) -> Result<()> {
        self.at(id, offset, bytes.len() as u64, |cache| {
            let mut copied = 0;
            if id == self.config.video {
                return cache.video(offset, bytes.len(), false, |file, count| {
                    let out = &mut bytes[copied..copied + count];
                    file.read_exact(out)?;
                    copied += count;
                    Ok(())
                });
            }
            while copied < bytes.len() {
                let key = (id, offset / PAGE_BYTES as u64);
                let start = offset as usize % PAGE_BYTES;
                let count = (bytes.len() - copied).min(PAGE_BYTES - start);
                let page = cache.boundary.get(&key).context("非正片边界数据尚未收到")?;
                ensure!(
                    (start..start + count).all(|n| page.written[n / 8] & (1 << (n % 8)) != 0),
                    "非正片边界数据尚未完整"
                );
                bytes[copied..copied + count].copy_from_slice(&page.bytes[start..start + count]);
                copied += count;
                offset += count as u64;
            }
            Ok(())
        })
    }

    fn pwrite_all(&self, id: usize, mut offset: u64, mut bytes: &[u8]) -> Result<()> {
        // librqbit may give the previous file an empty write at a file boundary.
        if bytes.is_empty() {
            return Ok(());
        }
        if let Some(error) = self.config.declined.get() {
            return Err(error.clone().into());
        }
        // Inspect before writing, without blocking unrelated playback reads or
        // a scheduler trying to recycle a different, unpinned piece.
        if id == self.config.video {
            self.check_range(id, offset, bytes.len() as u64)?;
            for chunk in bytes.chunks(256 << 10) {
                if let Err(error) = self.config.safety.inspect(chunk, &self.config.name) {
                    self.config.declined.record(error.clone());
                    return Err(error.into());
                }
            }
        }
        self.at(id, offset, bytes.len() as u64, |cache| {
            if id == self.config.video {
                return cache.video(offset, bytes.len(), true, |file, count| {
                    let (head, tail) = bytes.split_at(count);
                    bytes = tail;
                    file.write_all(head)
                });
            }
            while !bytes.is_empty() {
                let key = (id, offset / PAGE_BYTES as u64);
                ensure!(
                    cache.boundary.len() < MAX_PAGES || cache.boundary.contains_key(&key),
                    "非正片边界数据超过内存上限"
                );
                let start = offset as usize % PAGE_BYTES;
                let count = bytes.len().min(PAGE_BYTES - start);
                let page = cache.boundary.entry(key).or_insert_with(|| {
                    Box::new(Page {
                        bytes: [0; PAGE_BYTES],
                        written: [0; PAGE_BYTES / 8],
                    })
                });
                page.bytes[start..start + count].copy_from_slice(&bytes[..count]);
                for n in start..start + count {
                    page.written[n / 8] |= 1 << (n % 8);
                }
                bytes = &bytes[count..];
                offset += count as u64;
            }
            Ok(())
        })
    }

    fn remove_file(&self, _: usize, _: &Path) -> Result<()> {
        Ok(())
    }

    fn remove_directory_if_empty(&self, _: &Path) -> Result<()> {
        Ok(())
    }

    fn ensure_file_length(&self, _: usize, _: u64) -> Result<()> {
        Ok(())
    }

    fn take(&self) -> Result<Box<dyn TorrentStorage>> {
        Ok(Box::new(Self {
            config: self.config.clone(),
            cache: Mutex::new(self.cache.lock().unwrap().take()),
            lengths: self.lengths.clone(),
            budget: self.budget,
        }))
    }
}

#[cfg(windows)]
fn available(folder: &Path) -> Result<u128> {
    use std::{os::windows::ffi::OsStrExt, ptr::null_mut};
    use windows_sys::Win32::Storage::FileSystem::GetDiskFreeSpaceExW;

    let path: Vec<u16> = folder.as_os_str().encode_wide().chain([0]).collect();
    let mut free = 0u64;
    // Only the space available to this user counts (volume quotas included).
    let status = unsafe { GetDiskFreeSpaceExW(path.as_ptr(), &mut free, null_mut(), null_mut()) };
    ensure!(status != 0, "无法读取 BT 缓存设备的可用空间");
    Ok(free.into())
}

#[cfg(unix)]
fn available(folder: &Path) -> Result<u128> {
    use std::{ffi::CString, mem::MaybeUninit, os::unix::ffi::OsStrExt};

    let path = CString::new(folder.as_os_str().as_bytes())?;
    let mut stats = MaybeUninit::<libc::statvfs>::uninit();
    let status = unsafe { libc::statvfs(path.as_ptr(), stats.as_mut_ptr()) };
    ensure!(status == 0, "无法读取 BT 缓存设备的可用空间");
    let stats = unsafe { stats.assume_init() };
    let unit = if stats.f_frsize == 0 {
        stats.f_bsize
    } else {
        stats.f_frsize
    };
    Ok(u128::from(stats.f_bavail) * u128::from(unit))
}

pub fn check_space(folder: &Path) -> Result<()> {
    reserve(available(folder)?)
}

fn reserve(free: u128) -> Result<()> {
    ensure!(free >= 256 << 20, "可用空间不足，已停止 BT");
    Ok(())
}

#[cfg(test)]
#[test]
fn far_seek_does_not_allocate_the_hole_on_windows() -> Result<()> {
    let mut cache = Cache::new(tempfile::tempfile()?, 1 << 20, 0);
    let offset = (20u64 << 30) - 4;
    let bytes = b"verified";
    let mut cursor = 0;
    cache.video(offset, bytes.len(), true, |file, length| {
        file.write_all(&bytes[cursor..cursor + length])?;
        cursor += length;
        Ok(())
    })?;
    assert!(cache.file.metadata()?.len() <= 2 << 20);
    let mut actual = [0; 8];
    let mut cursor = 0;
    cache.video(offset, actual.len(), false, |file, length| {
        file.read_exact(&mut actual[cursor..cursor + length])?;
        cursor += length;
        Ok(())
    })?;
    assert_eq!(&actual, bytes);
    Ok(())
}

#[cfg(test)]
#[test]
fn disk_reserve_applies_to_every_cache() -> Result<()> {
    let folder = tempfile::tempdir()?;
    check_space(folder.path())?;
    assert!(reserve((256 << 20) - 1).is_err());
    assert!(reserve(256 << 20).is_ok());
    assert!(available(&folder.path().join("no-such-cache")).is_err());
    Ok(())
}

#[cfg(test)]
fn selected(folder: &Path) -> Result<SelectedStorage> {
    Ok(SelectedStorage {
        folder: folder.to_owned(),
        video: 0,
        name: "synthetic.mp4".into(),
        safety: Arc::new(MediaSafety::new()?),
        declined: Arc::default(),
    })
}

#[cfg(test)]
#[test]
fn discard_preserves_neighbours_and_recycled_slots_have_no_readable_holes() -> Result<()> {
    let folder = tempfile::tempdir()?;
    let size = PAGE_BYTES as u64;
    let length = 1u64 << 40;
    let file = selected(folder.path())?.create_cache(vec![length, 16])?;
    file.pwrite_all(0, 0, &vec![3; PAGE_BYTES * 3])?;
    file.pwrite_all(1, 0, b"side")?;
    file.discard_video(size - 3, size + 7)?;
    file.discard_video(size - 3, size + 7)?;
    file.discard_video(length, 0)?;
    assert!(file.discard_video(length, 1).is_err());
    assert!(file.discard_video(1, u64::MAX).is_err());
    assert!(file.try_discard_cache(1, 0, 1).is_err());
    let mut buf = [0; 4];
    file.pread_exact(1, 0, &mut buf)?;
    assert_eq!(&buf, b"side");
    for pos in [size - 7, 2 * size + 4] {
        file.pread_exact(0, pos, &mut buf)?;
        assert_eq!(buf, [3; 4]);
    }
    for pos in [size - 4, size, 2 * size + 3] {
        assert!(file.pread_exact(0, pos, &mut buf).is_err());
    }
    let far = length - size;
    file.pwrite_all(0, far + 5, b"new!")?;
    assert!(file.pread_exact(0, far + 4, &mut buf).is_err());
    file.pread_exact(0, far + 5, &mut buf)?;
    assert_eq!(&buf, b"new!");
    assert!(file.pread_exact(0, size, &mut buf).is_err());
    assert!(file.at(0, 0, 0, |cache| Ok(cache.file.metadata()?.len()))? <= 3 * size);
    file.discard_video(0, length)?;
    assert!(file.at(0, 0, 0, |cache| Ok(cache.blocks.is_empty()))?);
    Ok(())
}

#[cfg(test)]
#[test]
fn failed_video_writes_invalidate_overwritten_bytes_and_reuse_empty_slots() -> Result<()> {
    const BLOCK: usize = 4;
    const LEN: usize = 2 * BLOCK;
    let read = |cache: &mut Cache, range: Range<usize>| -> Result<Vec<u8>> {
        let mut bytes = Vec::new();
        cache.video(range.start as u64, range.len(), false, |file, count| {
            let start = bytes.len();
            bytes.resize(start + count, 0);
            file.read_exact(&mut bytes[start..])
        })?;
        Ok(bytes)
    };
    let check = |cache: &mut Cache,
                 shift: usize,
                 populated: bool,
                 range: Range<usize>,
                 failed_byte: usize|
     -> Result<()> {
        let case = (shift, populated, &range, failed_byte);
        if populated {
            cache.video(0, LEN, true, |file, count| {
                file.write_all(&[1; LEN][..count])
            })?;
        }
        let mut cursor = range.start;
        let result = cache.video(range.start as u64, range.len(), true, |file, count| {
            let written = (failed_byte - cursor).min(count);
            file.write_all(&[2; LEN][..written])?;
            cursor += written;
            if written < count {
                return Err(std::io::Error::other("simulated partial write"));
            }
            Ok(())
        });
        assert_eq!(
            result.unwrap_err().to_string(),
            "simulated partial write",
            "{case:?}"
        );

        // The attempted portion of the failed slot loses readability. Earlier
        // slots retain the new bytes and later slots retain their old state.
        let mut expected = [populated.then_some(1); LEN];
        let in_slot = (failed_byte + shift) % BLOCK;
        let failed_start = failed_byte.saturating_sub(in_slot).max(range.start);
        let failed_end = (failed_byte + BLOCK - in_slot).min(range.end);
        expected[range.start..failed_start].fill(Some(2));
        expected[failed_start..failed_end].fill(None);
        let mut occupied = [false; 3];
        for (offset, value) in expected.iter().enumerate() {
            occupied[(offset + shift) / BLOCK] |= value.is_some();
        }
        assert_eq!(
            cache.blocks.len(),
            occupied.into_iter().filter(|used| *used).count(),
            "{case:?}"
        );

        for lo in 0..LEN {
            for hi in lo + 1..=LEN {
                let want: Option<Vec<u8>> = expected[lo..hi].iter().copied().collect();
                assert_eq!(read(cache, lo..hi).ok(), want, "{case:?}, read {lo}..{hi}");
            }
        }
        cache.video(range.start as u64, range.len(), true, |file, count| {
            file.write_all(&[3; LEN][..count])
        })?;
        assert_eq!(
            read(cache, range.clone())?,
            [3; LEN][..range.len()],
            "{case:?}"
        );
        cache.discard(0, LEN as u64);
        Ok(())
    };
    for shift in 0..BLOCK {
        let mut cache = Cache::new(tempfile::tempfile()?, BLOCK as u64, shift as u64);
        for populated in [false, true] {
            for start in 0..LEN {
                for end in start + 1..=LEN {
                    for failed_byte in start..end {
                        check(&mut cache, shift, populated, start..end, failed_byte)?;
                    }
                }
            }
        }
        assert!(
            cache.file.metadata()?.len() <= (LEN + shift).div_ceil(BLOCK) as u64 * BLOCK as u64
        );
    }
    Ok(())
}

#[cfg(test)]
#[test]
fn rolling_cache_reuses_partial_and_misaligned_slots() -> Result<()> {
    let mut cache = Cache::new(tempfile::tempfile()?, 64, 11);
    for turn in 0..500 {
        let offset = (turn + 1) * 64 - 11;
        cache.video(offset + 20, 20, true, |f, n| f.write_all(&[4; 20][..n]))?;
        cache.video(offset, 20, true, |f, n| f.write_all(&[7; 20][..n]))?;
        cache.discard(offset + 12, 14);
        assert!(cache.video(offset + 10, 4, false, |_, _| Ok(())).is_err());
        cache.video(offset + 12, 14, true, |f, n| f.write_all(&[8; 14][..n]))?;
        let mut bytes = [0; 40];
        cache.video(offset, 40, false, |f, _| f.read_exact(&mut bytes))?;
        assert_eq!(&bytes[..12], &[7; 12]);
        assert_eq!(&bytes[12..26], &[8; 14]);
        assert_eq!(&bytes[26..], &[4; 14]);
        cache.discard(offset, 64);
    }
    assert!(cache.file.metadata()?.len() <= 64);
    Ok(())
}

#[cfg(test)]
async fn two_piece_session(
    path: &Path,
    folder: &Path,
    options: librqbit::SessionOptions,
) -> Result<(Arc<librqbit::Session>, Arc<librqbit::ManagedTorrent>)> {
    use librqbit::{
        AddTorrent, AddTorrentOptions, CreateTorrentOptions, Session, SessionOptions,
        create_torrent,
    };
    use tokio::time::{Duration, timeout};

    #[derive(Clone)]
    struct TwoPieces(SelectedStorage);
    impl StorageFactory for TwoPieces {
        type Storage = PieceFile;
        fn create(
            &self,
            shared: &ManagedTorrentShared,
            metadata: &TorrentMetadata,
        ) -> Result<PieceFile> {
            let mut file = self.0.create(shared, metadata)?;
            file.budget = 2 * PAGE_BYTES as u64;
            Ok(file)
        }
        fn clone_box(&self) -> BoxStorageFactory {
            self.clone().boxed()
        }
    }

    let torrent = create_torrent(
        path,
        CreateTorrentOptions {
            piece_length: Some(PAGE_BYTES as u32),
            ..Default::default()
        },
    )
    .await?;
    let session = Session::new_with_opts(
        folder.into(),
        SessionOptions {
            disable_dht: true,
            disable_dht_persistence: true,
            listen_loopback_only: true,
            ..options
        },
    )
    .await?;
    let handle = session
        .add_torrent(
            AddTorrent::from_bytes(torrent.as_bytes()?),
            Some(AddTorrentOptions {
                only_files: Some(vec![0]),
                disable_trackers: true,
                storage_factory: Some(TwoPieces(selected(folder)?).boxed()),
                ..Default::default()
            }),
        )
        .await?
        .into_handle()
        .context("missing torrent")?;
    timeout(Duration::from_secs(5), handle.wait_until_initialized()).await??;
    Ok((session, handle))
}

#[cfg(test)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rolling_v1_evicts_only_unpinned_pieces_and_rechecks_on_seek() -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncSeekExt};
    use tokio::time::{Duration, timeout};
    use tokio_util::sync::CancellationToken;

    let seed = tempfile::tempdir()?;
    let path = seed.path().join("synthetic.mp4");
    let data: Vec<_> = (0..4 * PAGE_BYTES + 17)
        .map(|i| (i / PAGE_BYTES + 1) as u8)
        .collect();
    std::fs::write(&path, &data)?;
    let folder = tempfile::tempdir()?;
    let (session, handle) = two_piece_session(&path, folder.path(), Default::default()).await?;
    let mut stream = handle.clone().stream(0)?;
    let live = handle.live().context("missing live torrent")?;
    let cancel = CancellationToken::new();
    let inject = |i: usize| {
        let end = ((i + 1) * PAGE_BYTES).min(data.len());
        live.inject_webseed_piece(i as u32, &data[i * PAGE_BYTES..end], &cancel)
    };
    for i in 0..5 {
        assert!(inject(i)?);
    }
    let mut buf = [9; 8];
    let back = PAGE_BYTES as u64;
    assert!(handle.read_verified_at(0, back, &mut buf).is_err());
    assert_eq!(buf, [9; 8]);
    assert_eq!(handle.read_verified_at(0, 0, &mut buf)?, 8);
    assert_eq!(buf, [1; 8]);
    assert_eq!(handle.stats().file_progress, [back + 17]);
    assert_eq!(live.get_approx_have_bytes(), back + 17);
    assert!(!handle.stats().finished);
    stream.seek(SeekFrom::Start(back)).await?;
    assert!(!live.inject_webseed_piece(1, &vec![0; PAGE_BYTES], &cancel)?);
    assert!(handle.read_verified_at(0, back, &mut buf).is_err());
    assert!(inject(1)?);
    timeout(Duration::from_secs(2), stream.read_exact(&mut buf)).await??;
    assert_eq!(buf, [2; 8]);
    assert_eq!(handle.read_verified_at(0, back, &mut buf)?, 8);
    assert_eq!(buf, [2; 8]);
    assert_eq!(handle.stats().progress_bytes, live.get_approx_have_bytes());
    assert_eq!(std::fs::read(&path)?, data);
    session.stop().await;
    Ok(())
}

#[cfg(test)]
mod rolling_peer {
    use super::*;
    use librqbit::{ManagedTorrent, PeerConnectionOptions, Session, SessionOptions};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};
    use tokio::time::{Duration, sleep, timeout};
    use tokio_util::sync::CancellationToken;

    const ACTIVE: Duration = Duration::from_millis(600);

    struct Fixture {
        session: Arc<Session>,
        torrent: Arc<ManagedTorrent>,
        socket: TcpStream,
        // Drop the Windows delete-on-close cache before removing its directory.
        _folder: tempfile::TempDir,
    }

    async fn frame(socket: &mut TcpStream, kind: u8) -> Result<Vec<u8>> {
        loop {
            let len = socket.read_u32().await? as usize;
            ensure!(len <= PAGE_BYTES + 9);
            let mut message = vec![0; len];
            socket.read_exact(&mut message).await?;
            if message.first() == Some(&kind) {
                return Ok(message);
            }
        }
    }

    async fn connect(options: SessionOptions) -> Result<Fixture> {
        let seed = tempfile::tempdir()?;
        let path = seed.path().join("synthetic.mp4");
        let data: Vec<_> = (0..6 * PAGE_BYTES)
            .map(|i| (i / PAGE_BYTES + 1) as u8)
            .collect();
        std::fs::write(&path, data)?;
        let folder = tempfile::tempdir()?;
        let (session, torrent) = two_piece_session(&path, folder.path(), options).await?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let live = torrent.live().context("missing live torrent")?;
        assert!(live.add_peer_if_not_seen(listener.local_addr()?)?);
        let (mut socket, _) = listener.accept().await?;
        let mut handshake = [0; 68];
        socket.read_exact(&mut handshake).await?;
        handshake[20..28].fill(0);
        handshake[48..].fill(42);
        socket.write_all(&handshake).await?;
        // Offer piece zero only. No other source can satisfy a later request.
        socket
            .write_all(&[0, 0, 0, 2, 5, 0x80, 0, 0, 0, 1, 1, 0, 0, 0, 1, 2])
            .await?;
        frame(&mut socket, 1).await?;
        frame(&mut socket, 2).await?;
        Ok(Fixture {
            session,
            torrent,
            socket,
            _folder: folder,
        })
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn stale_uploads_are_skipped_before_and_after_rate_limiting() -> Result<()> {
        timeout(Duration::from_secs(10), async {
            let mut opts = SessionOptions::default();
            opts.ratelimits.upload_bps = (PAGE_BYTES as u32).try_into().ok();
            let mut f = connect(opts).await?;
            let live = f.torrent.live().unwrap();
            let cancel = CancellationToken::new();
            let inject = |i| live.inject_webseed_piece(i, &vec![i as u8 + 1; PAGE_BYTES], &cancel);
            let request = |i| [0, 0, 0, 13, 6, 0, 0, 0, i, 0, 0, 0, 0, 0, 0, 64, 0];
            assert!(inject(1)?);
            frame(&mut f.socket, 4).await?;
            // Two requests consume one initial burst and leave one queued.
            f.socket
                .write_all(&[request(1), request(1)].concat())
                .await?;
            let first = frame(&mut f.socket, 7).await?;
            assert_eq!(&first[9..], &[2; PAGE_BYTES]);
            assert!(inject(2)?);
            assert!(inject(3)?);
            assert!(
                f.torrent
                    .read_verified_at(0, PAGE_BYTES as u64, &mut [0])
                    .is_err()
            );
            f.socket
                .write_all(&[request(1), request(3)].concat())
                .await?;
            let next = frame(&mut f.socket, 7).await?;
            assert_eq!(&next[1..5], &3u32.to_be_bytes());
            assert_eq!(&next[9..], &[4; PAGE_BYTES]);
            // Piece five was never verified or announced. Still reject it.
            f.socket.write_all(&request(5)).await?;
            while live.stats_snapshot().peer_stats.live != 0 {
                sleep(Duration::from_millis(10)).await;
            }
            assert_eq!(live.get_uploaded_bytes(), 2 * PAGE_BYTES as u64);
            f.session.stop().await;
            Ok::<_, anyhow::Error>(())
        })
        .await?
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn only_verified_idle_suppliers_get_extra_time() -> Result<()> {
        timeout(Duration::from_secs(15), async {
            for probe in [false, true] {
                let mut f = connect(SessionOptions {
                    peer_opts: Some(PeerConnectionOptions {
                        read_write_timeout: Some(ACTIVE),
                        ..Default::default()
                    }),
                    peer_quota: probe.then(|| Arc::new(librqbit::PeerQuota::new(64 << 20))),
                    ..Default::default()
                })
                .await?;
                let live = f.torrent.live().unwrap();
                let mut stream = f.torrent.clone().stream(0)?;
                let req = frame(&mut f.socket, 6).await?;
                assert_eq!(&req[1..5], &0u32.to_be_bytes());
                f.socket.write_u32(9 + PAGE_BYTES as u32).await?;
                f.socket.write_all(&[7, 0, 0, 0, 0, 0, 0, 0, 0]).await?;
                f.socket.write_all(&[1; PAGE_BYTES]).await?;
                let mut buf = vec![0; PAGE_BYTES];
                stream.read_exact(&mut buf).await?;
                assert_eq!(buf, vec![1; PAGE_BYTES]);
                sleep(ACTIVE * 2).await;
                if !probe {
                    assert_eq!(live.stats_snapshot().peer_stats.live, 1);
                    f.socket.write_all(&[0, 0, 0, 5, 4, 0, 0, 0, 1]).await?;
                    let next = frame(&mut f.socket, 6).await?;
                    assert_eq!(&next[1..5], &1u32.to_be_bytes());
                    // Control traffic must not keep an abandoned batch alive.
                    for _ in 0..12 {
                        if f.socket.write_u32(0).await.is_err() {
                            break;
                        }
                        sleep(ACTIVE / 6).await;
                    }
                }
                assert_eq!(live.stats_snapshot().peer_stats.live, 0);
                f.session.stop().await;
            }
            Ok::<_, anyhow::Error>(())
        })
        .await?
    }
}
