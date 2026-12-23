use super::{ToolContext, failure};
use crate::{Error, Result, check_cancel, storage::unchanged};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, Metadata, OpenOptions},
    io,
    ops::Range,
    os::unix::fs::{FileExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;
pub fn revision(data: &[u8]) -> String {
    format!("{:x}", Sha256::digest(data))
}
pub(super) fn resolve(context: &ToolContext, path: &str, missing: bool) -> Result<PathBuf> {
    let target = context
        .resolve_path(path, missing)
        .map_err(|error| match error {
            Error::Invalid(message) => failure(format!("Resolve {path:?}: {message}")),
            other => other,
        })?;
    if context.shell_enabled
        && (!missing || target.try_exists().map_err(io_error("Stat", &target))?)
    {
        return fs::canonicalize(&target).map_err(io_error("Resolve", &target));
    }
    if !context.shell_enabled {
        // resolve_path checks components below the chosen root. Also reject
        // a root that has itself been replaced with a link.
        let root = if context.session_dir.is_absolute() && target.starts_with(&context.session_dir)
        {
            &context.session_dir
        } else {
            context.cwd()
        };
        let info = fs::symlink_metadata(root).map_err(io_error("Stat", root))?;
        if !info.is_dir() {
            return Err(failure(format!(
                "Expected a directory without symlinks: {}",
                root.display()
            )));
        }
    }
    Ok(target)
}

pub(super) fn io_error<'a>(
    op: &'static str,
    path: &'a Path,
) -> impl FnOnce(io::Error) -> crate::Error + 'a {
    move |error| failure(format!("{op} {}: {error}", path.display()))
}

/// The opened descriptor pins the inode through review. Never use a pathname
/// to reopen an approved input for the actual copy.
pub(super) struct Snapshot {
    path: PathBuf,
    pub file: File,
    pub info: Metadata,
}

impl Snapshot {
    pub fn open(path: &Path) -> Result<Self> {
        let checked = fs::symlink_metadata(path).map_err(io_error("Stat", path))?;
        if !checked.is_file() {
            return Err(failure(format!(
                "{}: expected a regular file.",
                path.display()
            )));
        }
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
            .map_err(io_error("Open", path))?;
        let info = file.metadata().map_err(io_error("Stat", path))?;
        if !unchanged(&checked, &info) {
            return Err(failure(format!("{} changed during open.", path.display())));
        }
        Ok(Self {
            path: path.to_owned(),
            file,
            info,
        })
    }

    pub fn verify(&self, when: &str) -> Result<()> {
        let current = fs::symlink_metadata(&self.path).map_err(io_error("Stat", &self.path))?;
        let opened = self.file.metadata().map_err(io_error("Stat", &self.path))?;
        if !unchanged(&self.info, &current) || !unchanged(&self.info, &opened) {
            return Err(failure(format!(
                "{} changed {when}; read it again.",
                self.path.display()
            )));
        }
        Ok(())
    }

    pub fn read(&self, offset: u64, buf: &mut [u8]) -> Result<()> {
        self.file
            .read_exact_at(buf, offset)
            .map_err(io_error("Read", &self.path))
    }
}

/// Both the original and the replacement can be large files. Only inline
/// arguments and the current I/O chunk need to fit in memory.
pub(super) enum Input {
    Text(String),
    File(Snapshot),
}
impl Input {
    pub fn len(&self) -> u64 {
        match self {
            Self::Text(s) => s.len() as u64,
            Self::File(f) => f.info.len(),
        }
    }

    pub fn visit(
        &self,
        range: Range<u64>,
        cancel: &CancellationToken,
        mut visit: impl FnMut(&[u8]) -> Result<bool>,
    ) -> Result<()> {
        const CHUNK: usize = 64 * 1024;
        let mut start = range.start;
        let mut buf = vec![0; (range.end - start).min(CHUNK as u64) as usize];
        while start < range.end {
            check_cancel(cancel)?;
            let count = (range.end - start).min(CHUNK as u64) as usize;
            let bytes = match self {
                Self::Text(s) => &s.as_bytes()[start as usize..start as usize + count],
                Self::File(f) => {
                    f.read(start, &mut buf[..count])?;
                    &buf[..count]
                }
            };
            if !visit(bytes)? {
                break;
            }
            start += count as u64;
        }
        Ok(())
    }

    pub fn verify(&self, when: &str) -> Result<()> {
        if let Self::File(f) = self {
            f.verify(when)?;
        }
        Ok(())
    }
}
