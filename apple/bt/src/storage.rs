use anyhow::{Context, Result, ensure};
use librqbit::storage::{BoxStorageFactory, StorageFactory, StorageFactoryExt, TorrentStorage};
use librqbit::{ManagedTorrentShared, TorrentMetadata};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::Mutex;

/// Never use names or directory layouts from the torrent on disk. The selected
/// file can share pieces with its neighbours, so offsets span the whole torrent.
#[derive(Clone, Copy)]
pub struct AnonymousStorage;

impl StorageFactory for AnonymousStorage {
    type Storage = PieceFile;

    fn create(&self, _: &ManagedTorrentShared, metadata: &TorrentMetadata) -> Result<PieceFile> {
        let file = tempfile::tempfile()?;
        let files = metadata
            .file_infos
            .iter()
            .map(|f| (f.offset_in_torrent, f.len))
            .collect();
        Ok(PieceFile {
            file: Mutex::new(Some(file)),
            files,
        })
    }

    fn clone_box(&self) -> BoxStorageFactory {
        self.boxed()
    }
}

pub struct PieceFile {
    file: Mutex<Option<File>>,
    files: Vec<(u64, u64)>,
}

impl PieceFile {
    fn at(
        &self,
        id: usize,
        offset: u64,
        size: usize,
        operation: impl FnOnce(&mut File) -> std::io::Result<()>,
    ) -> Result<()> {
        let (start, length) = self.files[id];
        ensure!(
            offset <= length && size as u64 <= length - offset,
            "BT 分片越界"
        );
        let mut slot = self.file.lock().unwrap();
        let file = slot.as_mut().context("BT 缓存已释放")?;
        file.seek(SeekFrom::Start(start + offset))?;
        operation(file)?;
        Ok(())
    }
}

impl TorrentStorage for PieceFile {
    fn init(&mut self, _: &ManagedTorrentShared, _: &TorrentMetadata) -> Result<()> {
        Ok(())
    }

    fn pread_exact(&self, id: usize, offset: u64, buf: &mut [u8]) -> Result<()> {
        self.at(id, offset, buf.len(), |file| file.read_exact(buf))
    }

    fn pwrite_all(&self, id: usize, offset: u64, buf: &[u8]) -> Result<()> {
        self.at(id, offset, buf.len(), |file| file.write_all(buf))
    }

    // There are no named files or directories. Grow the cache on demand.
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
            file: Mutex::new(self.file.lock().unwrap().take()),
            files: self.files.clone(),
        }))
    }
}
