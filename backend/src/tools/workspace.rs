use super::failure;
use crate::{
    Result, check_cancel,
    storage::{same_file, unchanged},
};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, Metadata, OpenOptions},
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;
pub const FILE_LIMIT: usize = 1024 * 1024;
const RANGE_FILE_LIMIT: usize = 64 * 1024 * 1024;
pub const OUTPUT_LIMIT: usize = 32 * 1024;
pub fn revision(data: &[u8]) -> String {
    format!("{:x}", Sha256::digest(data))
}
pub fn text(data: &[u8]) -> Result<&str> {
    if data.contains(&0) {
        return Err(failure(
            "File contains NUL bytes; only UTF-8 text is supported.",
        ));
    }
    std::str::from_utf8(data).map_err(|_| failure("File is not valid UTF-8 text."))
}
pub fn relative_path(path: &str) -> Result<String> {
    if path.is_empty()
        || Path::new(path).is_absolute()
        || path.contains(['\0', '\\'])
        || path.len() > 4096
        || path.split('/').any(|p| p == "..")
    {
        return Err(failure(
            "Use a relative workspace path without '..' or backslashes.",
        ));
    }
    let path = path
        .split('/')
        .filter(|p| !p.is_empty() && *p != ".")
        .collect::<Vec<_>>()
        .join("/");
    Ok(if path.is_empty() { ".".into() } else { path })
}
pub struct TextFile {
    pub data: Vec<u8>,
    pub info: Metadata,
}
pub struct Workspace {
    pub root: PathBuf,
    identity: Metadata,
    pub cancel: CancellationToken,
}
impl Workspace {
    pub fn new(root: &str, cancel: CancellationToken) -> Result<Self> {
        check_cancel(&cancel)?;
        if !Path::new(root).is_absolute() {
            return Err(failure("Workspace must be an absolute directory path."));
        }
        let root = fs::canonicalize(root)?;
        let identity = fs::symlink_metadata(&root)?;
        if !identity.is_dir() {
            return Err(failure("Workspace must be a directory."));
        }
        Ok(Self {
            root,
            identity,
            cancel,
        })
    }
    // Component checks plus O_NOFOLLOW match the TS boundary; external ancestor
    // replacement races remain possible. These tools are not a sandbox.
    pub fn path(&self, path: &str, allow_missing: bool) -> Result<(PathBuf, Option<Metadata>)> {
        check_cancel(&self.cancel)?;
        let relative = relative_path(path)?;
        let target = if relative == "." {
            self.root.clone()
        } else {
            self.root.join(relative)
        };
        let components: Vec<_> = target.components().collect();
        let mut current = PathBuf::new();
        let mut found = false;
        let mut info = None;
        for (index, part) in components.iter().enumerate() {
            check_cancel(&self.cancel)?;
            current.push(part.as_os_str());
            let metadata = match fs::symlink_metadata(&current) {
                Ok(info) => info,
                Err(e)
                    if allow_missing
                        && index + 1 == components.len()
                        && found
                        && e.kind() == std::io::ErrorKind::NotFound =>
                {
                    return Ok((target, None));
                }
                Err(e) => return Err(e.into()),
            };
            if metadata.file_type().is_symlink() {
                return Err(failure(
                    "Symlinks are not followed by workspace file tools.",
                ));
            }
            if index + 1 < components.len() && !metadata.is_dir() {
                return Err(failure("Parent path must be a directory."));
            }
            if current == self.root {
                if !same_file(&metadata, &self.identity) || !metadata.is_dir() {
                    return Err(failure("Workspace changed."));
                }
                found = true;
            }
            info = Some(metadata);
        }
        if !found {
            return Err(failure("Path is outside the workspace."));
        }
        Ok((target, info))
    }
    pub(super) fn open_regular(&self, path: &str, limit: usize) -> Result<(File, Metadata)> {
        let (pathbuf, checked) = self.path(path, false)?;
        let checked = checked.unwrap();
        if !checked.is_file() {
            return Err(failure("Expected a regular file."));
        }
        if checked.len() > limit as u64 {
            return Err(failure(format!(
                "Read requires a regular UTF-8 file of at most {} MiB.",
                limit >> 20
            )));
        }
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(pathbuf)?;
        let info = file.metadata()?;
        if !info.is_file() || info.len() > limit as u64 || !same_file(&info, &checked) {
            return Err(failure(
                "File changed or exceeds the regular file size limit.",
            ));
        }
        Ok((file, info))
    }
    pub(super) fn verify_read(&self, path: &str, file: &File, info: &Metadata) -> Result<()> {
        let (_, latest) = self.path(path, false)?;
        if !unchanged(info, &file.metadata()?)
            || latest.as_ref().is_none_or(|m| !unchanged(info, m))
        {
            return Err(failure("File changed during reading; read it again."));
        }
        Ok(())
    }
    // Deliver complete UTF-8 fragments; hash the original bytes exactly once.
    pub fn stream_text(&self, path: &str, mut visit: impl FnMut(&str)) -> Result<String> {
        let (mut file, info) = self.open_regular(path, RANGE_FILE_LIMIT)?;
        let mut hash = Sha256::new();
        let mut buf = vec![0; 64 * 1024];
        let mut carry = 0;
        let mut total = 0;
        loop {
            check_cancel(&self.cancel)?;
            let n = file.read(&mut buf[carry..])?;
            if n == 0 {
                if carry != 0 {
                    return Err(failure("File is not valid UTF-8 text."));
                }
                break;
            }
            total += n;
            if total > RANGE_FILE_LIMIT {
                return Err(failure(format!(
                    "File exceeds {} MiB.",
                    RANGE_FILE_LIMIT >> 20
                )));
            }
            let bytes = &buf[..carry + n];
            if bytes[carry..].contains(&0) {
                return Err(failure(
                    "File contains NUL bytes; only UTF-8 text is supported.",
                ));
            }
            hash.update(&bytes[carry..]);
            match std::str::from_utf8(bytes) {
                Ok(s) => {
                    visit(s);
                    carry = 0;
                }
                Err(e) if e.error_len().is_none() => {
                    let valid = e.valid_up_to();
                    visit(std::str::from_utf8(&bytes[..valid]).unwrap());
                    carry = bytes.len() - valid;
                    buf.copy_within(valid..valid + carry, 0);
                }
                Err(_) => return Err(failure("File is not valid UTF-8 text.")),
            }
        }
        self.verify_read(path, &file, &info)?;
        Ok(format!("{:x}", hash.finalize()))
    }
    pub fn read(&self, path: &str) -> Result<TextFile> {
        let (file, info) = self.open_regular(path, FILE_LIMIT)?;
        let mut data = vec![];
        (&file)
            .take((FILE_LIMIT + 1) as u64)
            .read_to_end(&mut data)?;
        check_cancel(&self.cancel)?;
        if data.len() > FILE_LIMIT {
            return Err(failure("File exceeds 1 MiB."));
        }
        self.verify_read(path, &file, &info)?;
        text(&data)?;
        Ok(TextFile { data, info })
    }
    pub fn entries(&self, path: &str) -> Result<(Vec<String>, bool)> {
        let (directory, info) = self.path(path, false)?;
        let info = info.unwrap();
        if !info.is_dir() {
            return Err(failure("Choose a directory."));
        }
        let mut names = vec![];
        let mut truncated = false;
        for entry in fs::read_dir(directory)? {
            check_cancel(&self.cancel)?;
            if names.len() == 2000 {
                truncated = true;
                break;
            }
            names.push(entry?.file_name().to_string_lossy().into_owned());
        }
        let (_, latest) = self.path(path, false)?;
        if latest.as_ref().is_none_or(|m| !same_file(&info, m)) {
            return Err(failure("Directory changed during listing."));
        }
        names.sort();
        Ok((names, truncated))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_stops_on_cancellation_and_rejects_replaced_path() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("text");
        fs::write(&path, vec![b'x'; 200_000]).unwrap();
        let workspace =
            Workspace::new(root.path().to_str().unwrap(), CancellationToken::new()).unwrap();
        let mut visited = 0;
        let result = workspace.stream_text("text", |chunk| {
            visited += chunk.len();
            workspace.cancel.cancel();
        });
        assert!(result.is_err() && (1..200_000).contains(&visited));

        let workspace =
            Workspace::new(root.path().to_str().unwrap(), CancellationToken::new()).unwrap();
        let replacement = root.path().join("new");
        fs::write(&replacement, b"other").unwrap();
        let mut first = true;
        let result = workspace.stream_text("text", |_| {
            if first {
                fs::rename(&replacement, &path).unwrap();
                first = false;
            }
        });
        assert!(
            result
                .unwrap_err()
                .to_string()
                .contains("changed during reading")
        );
    }
}
