//! Optional preparation of a canonical JSON stage. Never write the source fd.
#[cfg(test)]
mod tests;
use super::{SESSION_LIMIT, discard_checkpoint, new_checkpoint_file, same_file, unchanged};
use crate::{Error, Result};
use std::{
    ffi::{CStr, CString},
    fs::{self, File, FileTimes, Metadata, OpenOptions},
    io,
    os::{
        fd::{AsRawFd, FromRawFd},
        macos::fs::{FileTimesExt, MetadataExt as _},
        unix::fs::{FileExt, MetadataExt, OpenOptionsExt},
    },
    path::Path,
    time::SystemTime,
};

// Below this size the extra opens, metadata checks and comparison aren't worthwhile.
const MIN_SIZE: usize = 256 * 1024;
const BLOCK: usize = 16 * 1024;
const NOFOLLOW: i32 = libc::O_NOFOLLOW | libc::O_NONBLOCK;
const CLONE_NOOWNERCOPY: u32 = 0x0002; // <sys/clonefile.h>; do not request CLONE_ACL

fn private_snapshot(info: &Metadata) -> bool {
    info.is_file()
        && info.nlink() == 1
        && info.uid() == unsafe { libc::getuid() }
        && info.mode() & 0o7777 == 0o600
        && info.st_flags() == 0
}

fn unsupported(e: &io::Error) -> bool {
    matches!(
        e.raw_os_error(),
        Some(libc::ENOTSUP | libc::EOPNOTSUPP | libc::ENOSYS)
    )
}

// listxattr does not report ACLs. Ask for just extended security: a length
// word and empty attrreference (no variable-sized value) means no ACL. Don't
// allocate or interpret arbitrary ACLs/xattrs, or strip them from a clone.
fn plain_metadata(file: &File) -> io::Result<bool> {
    let fd = file.as_raw_fd();
    let xattrs =
        unsafe { libc::flistxattr(fd, std::ptr::null_mut(), 0, libc::XATTR_SHOWCOMPRESSION) };
    if xattrs < 0 {
        return Err(io::Error::last_os_error());
    }
    if xattrs != 0 {
        return Ok(false);
    }
    let mut query = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: libc::ATTR_CMN_EXTENDED_SECURITY,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut size = 0u32;
    if unsafe {
        libc::fgetattrlist(
            fd,
            (&raw mut query).cast(),
            (&raw mut size).cast(),
            size_of::<u32>(),
            libc::FSOPT_REPORT_FULLSIZE,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(size as usize == size_of::<u32>() + size_of::<libc::attrreference_t>())
}

fn eligible_metadata(file: &File) -> io::Result<bool> {
    match plain_metadata(file) {
        Err(e) if unsupported(&e) => Ok(false),
        result => result,
    }
}

pub(super) fn try_stage(
    target: &Path,
    info: &Metadata,
    temp: &Path,
    data: &[u8],
) -> Result<Option<File>> {
    if data.len() < MIN_SIZE
        || !(MIN_SIZE as u64..=SESSION_LIMIT).contains(&info.len())
        || !private_snapshot(info)
    {
        return Ok(None);
    }
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(NOFOLLOW | libc::O_DIRECTORY)
        .open(temp.parent().ok_or(Error::Storage)?)?;
    let dir_info = dir.metadata()?;
    if dir_info.uid() != info.uid() || dir_info.mode() & 0o077 != 0 || !eligible_metadata(&dir)? {
        return Ok(None);
    }
    let source = match OpenOptions::new()
        .read(true)
        .custom_flags(NOFOLLOW)
        .open(target)
    {
        Ok(file) => file,
        // A read-denying ACL needn't deny atomic replacement. No clone or
        // mutation was attempted; only fall back for the same regular entry.
        Err(e)
            if e.kind() == io::ErrorKind::PermissionDenied
                && unchanged(info, &fs::symlink_metadata(target)?) =>
        {
            return Ok(None);
        }
        Err(e) => return Err(e.into()),
    };
    let opened = source.metadata()?;
    if !private_snapshot(&opened) || !unchanged(info, &opened) {
        return Err(Error::Storage);
    }
    if !eligible_metadata(&source)? {
        return Ok(None);
    }

    // clonefile copies mode bits regardless of umask. Sample the *actual*
    // 0600 create in this directory; never read/change the process-global mask.
    let probe = new_checkpoint_file(temp)?;
    fs::remove_file(temp)?;
    let fresh = probe.metadata()?;
    if fresh.uid() != info.uid()
        || fresh.mode() != info.mode()
        || fresh.st_flags() != 0
        || !eligible_metadata(&probe)?
    {
        return Ok(None);
    }

    let name = CString::new(temp.file_name().ok_or(Error::Storage)?.as_encoded_bytes())
        .map_err(|_| Error::Storage)?;
    let Some(stage) = open_clone(&source, &dir, &name)? else {
        return Ok(None);
    };
    let before = stage.metadata()?;
    if !private_snapshot(&before)
        || before.dev() != info.dev()
        || same_file(info, &before)
        || before.len() != info.len()
        || before.gid() != fresh.gid()
        || !unchanged(&before, &fs::symlink_metadata(temp)?)
    {
        return Err(Error::Storage); // ambiguous identity: don't write or unlink
    }
    let result = (|| {
        if !plain_metadata(&stage)? {
            return Err(Error::Storage);
        }
        patch(&stage, &before, data)?;
        // A fresh replacement has fresh timestamps, even for an identical save.
        stage.set_times(
            FileTimes::new()
                .set_created(fresh.created()?)
                .set_accessed(fresh.accessed()?)
                .set_modified(SystemTime::now()),
        )?;
        let after = stage.metadata()?;
        if !private_snapshot(&after)
            || after.len() != data.len() as u64
            || !unchanged(info, &fs::symlink_metadata(target)?)
        {
            return Err(Error::Storage);
        }
        Ok(())
    })();
    if let Err(e) = result {
        discard_checkpoint(&stage, temp);
        return Err(e);
    }
    Ok(Some(stage))
}

// Atomic, exclusive destination creation from a pinned, read-only fd. Only
// unsupported creation may fall back. After success, reopen relative to the
// same private directory; *any* subsequent failure aborts the checkpoint.
fn open_clone(source: &File, dir: &File, name: &CStr) -> io::Result<Option<File>> {
    let dir = dir.as_raw_fd();
    if unsafe { libc::fclonefileat(source.as_raw_fd(), dir, name.as_ptr(), CLONE_NOOWNERCOPY) } != 0
    {
        let e = io::Error::last_os_error();
        return if unsupported(&e) || e.raw_os_error() == Some(libc::EXDEV) {
            Ok(None)
        } else {
            Err(e)
        };
    }
    let fd = unsafe {
        libc::openat(
            dir,
            name.as_ptr(),
            libc::O_RDWR | libc::O_CLOEXEC | NOFOLLOW,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(Some(unsafe { File::from_raw_fd(fd) }))
}

fn patch(stage: &File, before: &Metadata, data: &[u8]) -> Result<()> {
    // Compare the private snapshot, NOT the live path or cached previous JSON.
    // The dirty list is bounded by SESSION_LIMIT / BLOCK. Finish the stable read
    // before our own writes can change the stage's ctime/mtime.
    let mut old = [0; BLOCK];
    let mut dirty = Vec::new();
    for (i, chunk) in data.chunks(BLOCK).enumerate() {
        let start = i * BLOCK;
        let end = start + chunk.len();
        if end as u64 <= before.len() {
            stage.read_exact_at(&mut old[..chunk.len()], start as u64)?;
            if old[..chunk.len()] == *chunk {
                continue;
            }
        }
        dirty.push(start..end);
    }
    if !unchanged(before, &stage.metadata()?) {
        return Err(Error::Storage);
    }
    for range in dirty {
        let offset = range.start as u64;
        stage.write_all_at(&data[range], offset)?;
    }
    if before.len() > data.len() as u64 {
        stage.set_len(data.len() as u64)?;
    }
    Ok(())
}
