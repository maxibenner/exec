//! A session owns one ordinary directory. Upload bodies never enter the transcript.
use crate::{Error, Result, core::*};
use bytes::Bytes;
use futures_util::{Stream, StreamExt};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{self, Read},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio::io::AsyncWriteExt;

pub(crate) const INLINE_STYLESHEET: &str = "exec.css";

/// New sessions get an ordinary, editable file. A fork may have copied a
/// customized stylesheet; never truncate it or follow a link at this name.
pub(crate) async fn seed_stylesheet(session: &Path) -> Result<()> {
    let path = session.join(INLINE_STYLESHEET);
    let save = |error| Error::Tool(format!("Create {}: {error}", path.display()));
    let mut css = match tokio::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .await
    {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => return Ok(()),
        Err(error) => return Err(save(error)),
    };
    css.write_all(include_bytes!("exec.css"))
        .await
        .map_err(save)?;
    css.flush().await.map_err(save)?;
    css.sync_all().await.map_err(save)
}

// A checked/canonicalized pathname can be swapped before open. Start at / on
// every read, including the root's ancestors, and never follow a link at any hop.
pub(crate) fn open_regular(path: &Path) -> io::Result<(fs::File, u64)> {
    use std::{
        ffi::CString,
        fs::File,
        os::{
            fd::{AsRawFd, FromRawFd},
            unix::ffi::OsStrExt,
        },
        path::Component,
    };
    let invalid_path = || {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "Expected a regular file without symlinks.",
        )
    };
    let mut file = File::open("/")?;
    let mut parts = path.components();
    if parts.next() != Some(Component::RootDir) {
        return Err(invalid_path());
    }
    let mut parts = parts.peekable();
    while let Some(part) = parts.next() {
        let Component::Normal(name) = part else {
            return Err(invalid_path());
        };
        let name = CString::new(name.as_bytes()).map_err(|_| invalid_path())?;
        let mut flags =
            libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY;
        if parts.peek().is_some() {
            flags |= libc::O_DIRECTORY;
        }
        // SAFETY: both the live directory descriptor and the C string outlive openat.
        let fd = unsafe { libc::openat(file.as_raw_fd(), name.as_ptr(), flags) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: openat returned a new owned descriptor.
        file = unsafe { File::from_raw_fd(fd) };
    }
    let metadata = file.metadata()?;
    if !metadata.is_file() {
        return Err(invalid_path());
    }
    Ok((file, metadata.len()))
}

pub struct FileStore {
    temporary: bool,
    identity: fs::Metadata,
    root: PathBuf,
}

fn private_dir(path: &Path) -> Result<()> {
    match fs::DirBuilder::new().mode(0o700).create(path) {
        Ok(()) => (),
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
        Err(e) => return Err(Error::Tool(format!("Create {}: {e}", path.display()))),
    }
    let info = fs::symlink_metadata(path)?;
    if !info.is_dir() || info.uid() != unsafe { libc::getuid() } || info.mode() & 0o077 != 0 {
        return Err(Error::Invalid("Expected a private session directory."));
    }
    Ok(())
}

/// The temporary file lives outside every publishable session root. Drop on
/// disconnect/cancellation, even if a partial request was accepted.
pub(crate) struct PreparedFile {
    temp: PathBuf,
    session: String,
    reference: FileRef,
}
impl Drop for PreparedFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.temp);
    }
}

impl Drop for FileStore {
    fn drop(&mut self) {
        if self.temporary && self.check().is_ok() {
            let _ = fs::remove_dir_all(&self.root);
        }
    }
}
impl FileStore {
    pub(crate) fn temporary() -> Result<Arc<Self>> {
        let root = std::env::temp_dir()
            .canonicalize()?
            .join(format!("exec-{}", new_id()));
        fs::DirBuilder::new().mode(0o700).create(&root)?;
        Ok(Arc::new(Self {
            temporary: true,
            identity: fs::symlink_metadata(&root)?,
            root,
        }))
    }
    fn check(&self) -> Result<()> {
        let info = fs::symlink_metadata(&self.root)?;
        if !crate::storage::same_file(&info, &self.identity)
            || !info.is_dir()
            || info.mode() & 0o077 != 0
        {
            return Err(Error::Storage);
        }
        Ok(())
    }

    pub async fn open(root: PathBuf) -> Result<Arc<Self>> {
        if !root.is_absolute() {
            return Err(Error::Invalid("Absolute session root required."));
        }
        private_dir(&root)?;
        Ok(Arc::new(Self {
            root: root.canonicalize()?,
            temporary: false,
            identity: fs::symlink_metadata(root)?,
        }))
    }
    pub(crate) fn session(&self, id: &str) -> Result<PathBuf> {
        self.check()?;
        if !valid_id(id) {
            return Err(Error::Invalid("Invalid session identifier."));
        }
        let dir = self.root.join(id);
        private_dir(&dir)?;
        Ok(dir)
    }
    pub(crate) async fn remove(&self, id: &str) -> Result<()> {
        self.check()?;
        if !valid_id(id) {
            return Err(Error::Storage);
        }
        match tokio::fs::remove_dir_all(self.root.join(id)).await {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(_) => Err(Error::Storage),
        }
    }
    pub(crate) async fn fork(&self, from: &str, to: &str, live: bool) -> Result<()> {
        let src = self.session(from)?;
        if !valid_id(to) {
            return Err(Error::Storage);
        }
        let dest = self.root.join(to);
        tokio::task::spawn_blocking(move || {
            fs::DirBuilder::new().mode(0o700).create(&dest)?;
            if let Err(e) = copy_tree(&src, &dest, live) {
                let _ = fs::remove_dir_all(&dest);
                return Err(Error::Tool(format!("Copy session {}: {e}", src.display())));
            }
            Ok(())
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub(crate) async fn prepare_upload(
        &self,
        session: String,
        id: String,
        name: String,
        chunks: impl Stream<Item = Result<Bytes>>,
    ) -> Result<PreparedFile> {
        if !valid_id(&session) || !valid_id(&id) || !valid_file_name(&name) {
            return Err(Error::Invalid("Invalid upload name or ID."));
        }
        self.check()?;
        let temp = self.root.join(format!(".upload-{id}"));
        let mut output = tokio::fs::OpenOptions::new()
            .write(true)
            .mode(0o600)
            .create_new(true)
            .open(&temp)
            .await?;
        let mut prepared = PreparedFile {
            temp,
            session,
            reference: FileRef {
                path: format!("$SESSION/inputs/{name}"),
                name,
                id,
                byte_count: 0,
                sha256: String::new(),
                media: None,
            },
        };
        let mut hash = Sha256::new();
        futures_util::pin_mut!(chunks);
        while let Some(bytes) = chunks.next().await {
            let bytes = bytes?;
            output
                .write_all(&bytes)
                .await
                .map_err(|e| Error::Tool(format!("Upload {}: {e}", prepared.reference.name)))?;
            hash.update(&bytes);
            prepared.reference.byte_count += bytes.len();
        }
        output.flush().await?;
        output.sync_all().await?;
        prepared.reference.sha256 = format!("{:x}", hash.finalize());
        Ok(prepared)
    }
    pub(crate) async fn put_prepared(&self, mut upload: PreparedFile) -> Result<FileRef> {
        let inputs = self.session(&upload.session)?.join("inputs");
        private_dir(&inputs)?;
        let original = Path::new(&upload.reference.name);
        let stem = original.file_stem().unwrap().to_string_lossy();
        let ext = original
            .extension()
            .map(|e| format!(".{}", e.to_string_lossy()))
            .unwrap_or_default();
        // Exclusive link is atomic, including when two drops have the same name.
        for n in 1u64.. {
            let name = if n == 1 {
                upload.reference.name.clone()
            } else {
                format!("{stem} ({n}){ext}")
            };
            match tokio::fs::hard_link(&upload.temp, inputs.join(&name)).await {
                Ok(()) => {
                    upload.reference.path = format!("$SESSION/inputs/{name}");
                    return Ok(upload.reference.clone());
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(Error::Tool(format!("Save {name}: {e}"))),
            }
        }
        unreachable!()
    }
}

// A live fork already has a checked descriptor. Clone that exact file on APFS
// rather than reopening its path or reading a large attachment byte by byte.
#[cfg(target_os = "macos")]
fn clone_live_file(input: &fs::File, dest: &Path) -> bool {
    use std::{ffi::CString, os::fd::AsRawFd};
    let Ok(path) = CString::new(dest.as_os_str().as_encoded_bytes()) else {
        return false;
    };
    const CLONE_NOOWNERCOPY: u32 = 0x0002; // <sys/clonefile.h>
    // SAFETY: the source descriptor and NUL-terminated destination outlive the call.
    unsafe {
        libc::fclonefileat(
            input.as_raw_fd(),
            libc::AT_FDCWD,
            path.as_ptr(),
            CLONE_NOOWNERCOPY,
        ) == 0
    }
}

/// Session files are never hard-linked across a fork. `fs::copy` uses the
/// platform copy primitive (including macOS clonefile when available).
fn copy_tree(from: &Path, to: &Path, live: bool) -> io::Result<()> {
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let src = entry.path();
        let dest = to.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            fs::DirBuilder::new().mode(0o700).create(&dest)?;
            copy_tree(&src, &dest, live)?;
            fs::set_permissions(dest, entry.metadata()?.permissions())?;
        } else if kind.is_file() && live {
            // Do not chase an actively growing log or block on a replaced FIFO.
            let input = fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(src)?;
            let metadata = input.metadata()?;
            if !metadata.is_file() {
                return Err(io::Error::other("Session file changed during fork"));
            }
            #[cfg(target_os = "macos")]
            if clone_live_file(&input, &dest) {
                continue;
            }
            let mut output = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(dest)?;
            io::copy(&mut input.take(metadata.len()), &mut output)?;
            output.set_permissions(metadata.permissions())?;
        } else if kind.is_file() {
            fs::copy(src, dest)?;
        } else if kind.is_symlink() {
            std::os::unix::fs::symlink(fs::read_link(src)?, dest)?;
        }
        // A running process's Unix sockets and pipes are not assets.
    }
    Ok(())
}

pub struct SessionAudio(pub PathBuf);
#[async_trait::async_trait]
impl AudioReader for SessionAudio {
    async fn load_audio(&self, file: &FileRef) -> Result<AudioInput> {
        file.validate()?;
        let media =
            audio_media_type(&file.name).ok_or(Error::Invalid("Unsupported audio attachment."))?;
        let dir = self.0.join("inputs");
        let name = file
            .path
            .strip_prefix("$SESSION/inputs/")
            .filter(|n| valid_file_name(n))
            .ok_or(Error::Invalid("Invalid attachment path."))?
            .to_owned();
        let count = file.byte_count;
        let expected = file.sha256.clone();
        tokio::task::spawn_blocking(move || {
            private_dir(&dir)?;
            let handle = fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(dir.join(name))?;
            if !handle.metadata()?.is_file() {
                return Err(Error::Invalid("Not a regular audio file."));
            }
            let mut data = Vec::new();
            handle
                .take(MAX_MESSAGE_IMAGE_BYTES as u64 + 1)
                .read_to_end(&mut data)?;
            if data.len() != count || format!("{:x}", Sha256::digest(&data)) != expected {
                return Err(Error::Invalid(
                    "Audio changed after selection. Attach it again.",
                ));
            }
            AudioInput::from_verified_bytes(media, &data)
        })
        .await
        .map_err(|_| Error::Internal)?
    }
}
