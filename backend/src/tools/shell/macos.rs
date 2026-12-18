use super::{failure, new_id};
use crate::{
    Result, check_cancel,
    core::{FileRef, shell_attachment_path, validate_message_files},
};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;

pub(super) fn scope() -> &'static str {
    "Starts in the selected workspace with normal OS permissions; not sandboxed by Exec. Selected attachments use temporary copies in $TMPDIR for that call. Do not access unrelated private data."
}

pub(super) fn select_files(value: Option<&Value>, available: &[FileRef]) -> Result<Vec<FileRef>> {
    let Some(value) = value else {
        return Ok(vec![]);
    };
    let invalid = || failure("Use up to four file_ids from the attachments in this conversation.");
    let ids = value
        .as_array()
        .filter(|ids| ids.len() <= 4)
        .ok_or_else(invalid)?;
    let files = ids
        .iter()
        .map(|id| {
            let id = id.as_str().ok_or_else(invalid)?;
            available
                .iter()
                .find(|file| file.id == id)
                .cloned()
                .ok_or_else(invalid)
        })
        .collect::<Result<Vec<_>>>()?;
    validate_message_files(&files)?;
    Ok(files)
}

pub(super) struct ScratchDir(PathBuf);
impl ScratchDir {
    pub(super) fn new() -> Result<Self> {
        let failed =
            |_| failure("Could not create private shell scratch space. The command did not start.");
        let parent = std::env::temp_dir().canonicalize().map_err(failed)?;
        let path = parent.join(format!("exec-shell-{}", new_id()));
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .map_err(failed)?;
        Ok(Self(path))
    }

    pub(super) fn stage(&self, files: &[FileRef], cancel: &CancellationToken) -> Result<()> {
        let failed = || {
            failure("An attached file could not be staged or changed. The command did not start.")
        };
        for reference in files {
            check_cancel(cancel)?;
            // The runner selects references from consumed user messages, not from command
            // text. Copy verified bytes, never link the private original into writable scratch.
            let file = fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&reference.path)
                .map_err(|_| failed())?;
            let meta = file.metadata().map_err(|_| failed())?;
            if !meta.is_file() || meta.len() != reference.byte_count as u64 {
                return Err(failed());
            }
            let path = self.0.join(shell_attachment_path(reference));
            fs::create_dir_all(path.parent().unwrap()).map_err(|_| failed())?;
            let mut copy = fs::File::create_new(path).map_err(|_| failed())?;
            let mut source = file.take(meta.len() + 1);
            let mut hash = Sha256::new();
            let mut buffer = vec![0; 128 * 1024];
            loop {
                check_cancel(cancel)?;
                let size = source.read(&mut buffer).map_err(|_| failed())?;
                if size == 0 {
                    break;
                }
                hash.update(&buffer[..size]);
                copy.write_all(&buffer[..size]).map_err(|_| failed())?;
            }
            if source.limit() != 1
                || !format!("{:x}", hash.finalize()).eq_ignore_ascii_case(&reference.sha256)
            {
                return Err(failed());
            }
        }
        Ok(())
    }

    pub(super) fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for ScratchDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
