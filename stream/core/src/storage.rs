use crate::safety::MediaSafety;
use anyhow::{Context, Result, ensure};
use librqbit::storage::{BoxStorageFactory, StorageFactory, StorageFactoryExt, TorrentStorage};
use librqbit::{ManagedTorrentShared, TorrentMetadata};
use std::{
    collections::HashMap,
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
};

const PAGE_BYTES: usize = 16 << 10;
const MAX_PAGES: usize = (128 << 20) / PAGE_BYTES;

/// A randomly named cache only for the selected film. Neighbouring files can
/// share hashed pieces with it; those boundary bytes stay in bounded memory.
#[derive(Clone)]
pub struct SelectedStorage {
    pub folder: PathBuf,
    pub video: usize,
    pub name: String,
    pub safety: Arc<MediaSafety>,
    pub declined: Arc<AtomicBool>,
}

impl StorageFactory for SelectedStorage {
    type Storage = PieceFile;

    fn create(&self, _: &ManagedTorrentShared, metadata: &TorrentMetadata) -> Result<PieceFile> {
        self.create_cache(metadata.file_infos.iter().map(|f| f.len).collect())
    }

    fn clone_box(&self) -> BoxStorageFactory {
        self.clone().boxed()
    }
}

impl SelectedStorage {
    pub fn create_cache(&self, lengths: Vec<u64>) -> Result<PieceFile> {
        let file = tempfile::tempfile_in(&self.folder).context("无法创建 BT 临时缓存")?;
        Ok(PieceFile {
            config: self.clone(),
            cache: Mutex::new(Some(Cache {
                file,
                boundary: HashMap::new(),
                #[cfg(windows)]
                blocks: HashMap::new(),
            })),
            lengths,
        })
    }
}

struct Cache {
    file: File,
    boundary: HashMap<(usize, u64), Box<Page>>,
    #[cfg(windows)]
    blocks: HashMap<u64, u64>,
}

impl Cache {
    #[cfg(windows)]
    fn video(
        &mut self,
        mut offset: u64,
        mut size: usize,
        writing: bool,
        mut io: impl FnMut(&mut File, usize) -> std::io::Result<()>,
    ) -> Result<()> {
        // NTFS can grow a non-sparse file through the entire skipped range.
        // Map each logical MiB into an append-only physical MiB block; this also works on exFAT.
        const BLOCK: u64 = 1 << 20;
        while size != 0 {
            let physical_end = self.blocks.len() as u64 * BLOCK;
            let key = offset / BLOCK;
            let block = if writing {
                *self.blocks.entry(key).or_insert(physical_end)
            } else {
                *self.blocks.get(&key).context("BT 视频区间尚未写入")?
            };
            let start = offset % BLOCK;
            let count = size.min((BLOCK - start) as usize);
            self.file.seek(SeekFrom::Start(block + start))?;
            io(&mut self.file, count)?;
            offset += count as u64;
            size -= count;
        }
        Ok(())
    }

    #[cfg(not(windows))]
    fn video(
        &mut self,
        offset: u64,
        size: usize,
        _: bool,
        mut io: impl FnMut(&mut File, usize) -> std::io::Result<()>,
    ) -> Result<()> {
        self.file.seek(SeekFrom::Start(offset))?;
        io(&mut self.file, size)?;
        Ok(())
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
}

impl PieceFile {
    fn at<T>(
        &self,
        id: usize,
        offset: u64,
        bytes: usize,
        operation: impl FnOnce(&mut Cache) -> Result<T>,
    ) -> Result<T> {
        let length = self.lengths[id];
        ensure!(
            offset <= length && bytes as u64 <= length - offset,
            "BT 分片越界"
        );
        let mut slot = self.cache.lock().unwrap();
        operation(slot.as_mut().context("BT 缓存已释放")?)
    }
}

impl TorrentStorage for PieceFile {
    fn init(&mut self, _: &ManagedTorrentShared, _: &TorrentMetadata) -> Result<()> {
        Ok(())
    }

    fn pread_exact(&self, id: usize, mut offset: u64, bytes: &mut [u8]) -> Result<()> {
        self.at(id, offset, bytes.len(), |cache| {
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
        self.at(id, offset, bytes.len(), |cache| {
            if id == self.config.video {
                for chunk in bytes.chunks(256 << 10) {
                    if let Err(error) = self.config.safety.inspect(chunk, &self.config.name) {
                        self.config.declined.store(true, Ordering::Release);
                        return Err(error);
                    }
                }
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

#[cfg(all(test, windows))]
#[test]
fn far_seek_does_not_allocate_the_hole_on_windows() -> Result<()> {
    let mut cache = Cache {
        file: tempfile::tempfile()?,
        boundary: HashMap::new(),
        blocks: HashMap::new(),
    };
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
