//! Raw access to repository files by path, for lock files. rustic's backends have no lock file type.
//! Also a backend wrapper that writes an index or snapshot only while the lock is valid.

use std::{
    path::PathBuf,
    sync::{Arc, OnceLock, Weak},
};

use anyhow::{Context, Result};
use rustic_core::{
    ErrorKind, FileType, Id, ReadBackend, RusticError, RusticResult, WriteBackend,
};

use crate::lock::Lock;

pub trait Store: Send + Sync {
    /// File names in a folder of the repository.
    fn list(&self, dir: &str) -> Result<Vec<String>>;
    /// The names of all packs. A missing `data` folder is an error, for example after the disk was removed.
    fn list_packs(&self) -> Result<Vec<String>>;
    fn read(&self, path: &str) -> Result<Vec<u8>>;
    /// Writes a file under a temporary name, then renames it, so it never appears half-written.
    fn write(&self, path: &str, data: &[u8]) -> Result<()>;
    fn remove(&self, path: &str) -> Result<()>;
    /// False once the connection is gone for good.
    fn alive(&self) -> bool {
        true
    }
}

pub struct LocalStore(pub PathBuf);

impl Store for LocalStore {
    fn list(&self, dir: &str) -> Result<Vec<String>> {
        let d = self.0.join(dir);
        let rd = match std::fs::read_dir(&d) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            r => r.with_context(|| format!("listing {}", d.display()))?,
        };
        let mut out = Vec::new();
        for e in rd {
            let name = e?.file_name().to_string_lossy().into_owned();
            if !name.contains('-') && !name.starts_with('.') {
                out.push(name);
            }
        }
        Ok(out)
    }

    fn list_packs(&self) -> Result<Vec<String>> {
        let data = self.0.join("data");
        let mut out = Vec::new();
        for e in std::fs::read_dir(&data).with_context(|| format!("listing {}", data.display()))? {
            let name = e?.file_name().to_string_lossy().into_owned();
            if name.len() == 2 {
                out.extend(self.list(&format!("data/{name}"))?);
            }
        }
        Ok(out)
    }

    fn read(&self, path: &str) -> Result<Vec<u8>> {
        Ok(std::fs::read(self.0.join(path))?)
    }

    fn write(&self, path: &str, data: &[u8]) -> Result<()> {
        let dst = self.0.join(path);
        if let Some(dir) = dst.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let tmp = dst.with_file_name(format!(
            "{}-tmp-{}",
            dst.file_name().unwrap().to_string_lossy(),
            std::process::id()
        ));
        std::fs::write(&tmp, data)?;
        std::fs::rename(&tmp, &dst)?;
        Ok(())
    }

    fn remove(&self, path: &str) -> Result<()> {
        Ok(std::fs::remove_file(self.0.join(path))?)
    }
}

/// Passes everything to the real backend. Once `lock` is set, writes go through it.
pub struct Guarded {
    pub inner: Arc<dyn WriteBackend>,
    pub lock: Arc<OnceLock<Weak<Lock>>>,
}

impl Guarded {
    /// Records listed index files with the lock, because the run relies on them.
    fn listed<T>(&self, tpe: FileType, list: impl FnOnce() -> RusticResult<Vec<T>>, id: impl Fn(&T) -> &Id) -> RusticResult<Vec<T>> {
        match self.lock.get().and_then(Weak::upgrade) {
            Some(lock) if tpe == FileType::Index => {
                lock.list_index(list, |all| all.iter().map(|x| id(x).to_hex().to_string()).collect())
            }
            _ => list(),
        }
    }
}

impl std::fmt::Debug for Guarded {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.inner.fmt(f)
    }
}

impl ReadBackend for Guarded {
    fn location(&self) -> String {
        self.inner.location()
    }
    fn list_with_size(&self, tpe: FileType) -> RusticResult<Vec<(Id, u32)>> {
        self.listed(tpe, || self.inner.list_with_size(tpe), |(id, _)| id)
    }
    fn list(&self, tpe: FileType) -> RusticResult<Vec<Id>> {
        self.listed(tpe, || self.inner.list(tpe), |id| id)
    }
    fn read_full(&self, tpe: FileType, id: &Id) -> RusticResult<bytes::Bytes> {
        self.inner.read_full(tpe, id)
    }
    fn read_partial(
        &self,
        tpe: FileType,
        id: &Id,
        cacheable: bool,
        offset: u32,
        length: u32,
    ) -> RusticResult<bytes::Bytes> {
        self.inner.read_partial(tpe, id, cacheable, offset, length)
    }
    fn warmup_path(&self, tpe: FileType, id: &Id) -> String {
        self.inner.warmup_path(tpe, id)
    }
}

impl WriteBackend for Guarded {
    fn create(&self) -> RusticResult<()> {
        self.inner.create()
    }
    fn write_bytes(&self, tpe: FileType, id: &Id, cacheable: bool, buf: rustic_core::BytesList) -> RusticResult<()> {
        let write = || self.inner.write_bytes(tpe, id, cacheable, buf);
        let Some(lock) = self.lock.get() else { return write() };
        let lock = lock.upgrade().ok_or_else(|| RusticError::new(ErrorKind::Backend, "The repository is no longer locked."))?;
        let name = id.to_hex();
        let undo = || _ = self.inner.remove(tpe, id, cacheable);
        match tpe {
            FileType::Pack => lock.write_pack(&name, write),
            FileType::Index => lock.write_guarded(Some(&name), write, undo),
            FileType::Snapshot => lock.write_guarded(None, write, undo),
            FileType::Config | FileType::Key => write(),
        }
    }
    fn remove(&self, tpe: FileType, id: &Id, cacheable: bool) -> RusticResult<()> {
        self.inner.remove(tpe, id, cacheable)
    }
}
