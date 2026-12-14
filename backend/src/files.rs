//! Private session directories, with globally indexed references so forks share ownership.
use crate::{Error, Result, core::*};
use sha2::{Digest, Sha256};
use std::{
    ffi::CString,
    fs::{self, File, Metadata, OpenOptions},
    io::{Read, Write},
    os::fd::{AsRawFd, FromRawFd},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Arc,
};

#[derive(Clone)]
pub struct FileStore {
    root: PathBuf,
    identity: Arc<Metadata>,
}
enum OwnedRead<'a> {
    Text(&'a SessionFileRef),
    Audio(&'a FileRef),
}
impl OwnedRead<'_> {
    fn id(&self) -> &str {
        match self {
            Self::Text(text) => &text.file_id,
            Self::Audio(audio) => &audio.id,
        }
    }
    fn matches_manifest(&self, reference: &FileRef) -> bool {
        match self {
            Self::Text(text) => {
                reference.name == text.name
                    && reference.sha256 == text.revision
                    && reference.byte_count <= MAX_SESSION_FILE_BYTES
            }
            // FileRef validation already enforces the attachment byte limit.
            Self::Audio(audio) => reference == *audio,
        }
    }
    fn allows_links(&self, m: &Metadata) -> bool {
        matches!(self, Self::Text(_)) || m.nlink() == 1
    }
}

/// Input and reference validation must finish before durable ownership is reserved.
pub(crate) struct PreparedFile {
    session: String,
    reference: FileRef,
    bytes: Vec<u8>,
}
fn invalid() -> Error {
    Error::Invalid("File attachment storage is unavailable or invalid.")
}
fn private_dir(path: &Path) -> Result<()> {
    match fs::DirBuilder::new().mode(0o700).create(path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
        Err(e) => return Err(e.into()),
    }
    let m = fs::symlink_metadata(path)?;
    if !m.is_dir() || m.mode() & 0o077 != 0 || m.uid() != unsafe { libc::getuid() } {
        return Err(invalid());
    }
    Ok(())
}
impl FileStore {
    pub async fn open(root: PathBuf) -> Result<Arc<Self>> {
        tokio::task::spawn_blocking(move || {
            if !root.is_absolute() {
                return Err(invalid());
            }
            private_dir(&root)?;
            let root = fs::canonicalize(root)?;
            let identity = Arc::new(fs::symlink_metadata(&root)?);
            Ok(Arc::new(Self { root, identity }))
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    fn check(&self) -> Result<()> {
        if !crate::storage::same_file(&fs::symlink_metadata(&self.root)?, &self.identity) {
            return Err(invalid());
        }
        Ok(())
    }
    fn index(&self, id: &str) -> Result<PathBuf> {
        if !valid_id(id) {
            return Err(invalid());
        }
        Ok(self.root.join(format!("{id}.json")))
    }
    fn read(&self, id: &str, deleting: bool) -> Result<FileRef> {
        self.check()?;
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(self.index(id)?)?;
        let reference = self.read_manifest(&file, id)?;
        let path = Path::new(&reference.path);
        let asset = path.parent().ok_or_else(invalid)?;
        let session = asset.parent().ok_or_else(invalid)?;
        for directory in [session, asset] {
            match fs::symlink_metadata(directory) {
                Ok(m)
                    if m.is_dir()
                        && m.mode() & 0o077 == 0
                        && m.uid() == unsafe { libc::getuid() } => {}
                Err(e) if deleting && e.kind() == std::io::ErrorKind::NotFound => {}
                _ => return Err(invalid()),
            }
        }
        match fs::symlink_metadata(path) {
            Ok(m)
                if m.is_file()
                    && m.len() == reference.byte_count as u64
                    && m.mode() & 0o077 == 0
                    && m.uid() == unsafe { libc::getuid() } => {}
            Err(e) if deleting && e.kind() == std::io::ErrorKind::NotFound => {}
            _ => return Err(invalid()),
        }
        Ok(reference)
    }
    fn read_manifest(&self, file: &File, id: &str) -> Result<FileRef> {
        let m = file.metadata()?;
        if !m.is_file()
            || m.len() > 8192
            || m.mode() & 0o077 != 0
            || m.uid() != unsafe { libc::getuid() }
        {
            return Err(invalid());
        }
        let mut bytes = Vec::new();
        file.take(8193).read_to_end(&mut bytes)?;
        if bytes.len() != m.len() as usize || !crate::storage::unchanged(&m, &file.metadata()?) {
            return Err(invalid());
        }
        let reference: FileRef = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
        reference.validate()?;
        let path = Path::new(&reference.path);
        let asset = path.parent().ok_or_else(invalid)?;
        let session = asset.parent().ok_or_else(invalid)?;
        if reference.id != id
            || path.file_name().and_then(|s| s.to_str()) != Some(&reference.name)
            || asset.file_name().and_then(|s| s.to_str()) != Some(id)
            || session.parent() != Some(self.root.as_path())
            || !session
                .file_name()
                .and_then(|s| s.to_str())
                .is_some_and(valid_id)
        {
            return Err(invalid());
        }
        Ok(reference)
    }
    /// Blocking read shared by text and audio. Compare the caller's ownership record
    /// to the private manifest before opening the payload or allocating for its bytes.
    fn read_owned_bytes(&self, owned: OwnedRead<'_>) -> Result<Vec<u8>> {
        let id = owned.id();
        if !valid_id(id) {
            return Err(invalid());
        }
        let root = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(&self.root)?;
        let root_info = root.metadata()?;
        if root_info.mode() & 0o077 != 0
            || root_info.uid() != unsafe { libc::getuid() }
            || !crate::storage::same_file(&root_info, &self.identity)
        {
            return Err(invalid());
        }
        let (index, before) = open_private_at(&root, &format!("{id}.json"), false)?;
        if !owned.allows_links(&before) {
            return Err(invalid());
        }
        let reference = self.read_manifest(&index, id)?;
        if !owned.allows_links(&index.metadata()?) || !owned.matches_manifest(&reference) {
            return Err(invalid());
        }
        // read_manifest validated root/session/id/name. Pin each directory; never
        // reopen the absolute payload path or follow links during a replacement race.
        let session_id = Path::new(&reference.path)
            .strip_prefix(&self.root)
            .ok()
            .and_then(|p| p.iter().next())
            .and_then(|s| s.to_str())
            .filter(|s| valid_id(s))
            .ok_or_else(invalid)?;
        let (session, _) = open_private_at(&root, session_id, true)?;
        let (asset, _) = open_private_at(&session, id, true)?;
        let (file, before) = open_private_at(&asset, &reference.name, false)?;
        if !owned.allows_links(&before) || before.len() != reference.byte_count as u64 {
            return Err(invalid());
        }
        let mut bytes = Vec::with_capacity(reference.byte_count);
        (&file).take(before.len() + 1).read_to_end(&mut bytes)?;
        let after = file.metadata()?;
        if !owned.allows_links(&after)
            || bytes.len() != reference.byte_count
            || !crate::storage::unchanged(&before, &after)
            || format!("{:x}", Sha256::digest(&bytes)) != reference.sha256
        {
            return Err(invalid());
        }
        Ok(bytes)
    }

    /// Internal only. The caller must select this version from the conversation's SessionFiles.
    pub(crate) async fn load_session_file(&self, owned: SessionFileRef) -> Result<String> {
        if !valid_session_file_name(&owned.name) {
            return Err(invalid());
        }
        let store = self.clone();
        tokio::task::spawn_blocking(move || {
            let bytes = store.read_owned_bytes(OwnedRead::Text(&owned))?;
            if bytes.contains(&0) {
                return Err(invalid());
            }
            let text = String::from_utf8(bytes).map_err(|_| invalid())?;
            if valid_html_name(&owned.name) && text.trim().is_empty() {
                return Err(invalid());
            }
            Ok(text)
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub async fn resolve(&self, ids: Vec<String>) -> Result<Vec<FileRef>> {
        if ids.len() > 4 {
            return Err(Error::Invalid("Attach up to four files."));
        }
        let store = self.clone();
        tokio::task::spawn_blocking(move || {
            let refs = ids
                .iter()
                .map(|id| store.read(id, false))
                .collect::<Result<Vec<_>>>()?;
            validate_message_files(&refs)?;
            Ok(refs)
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub(crate) async fn prepare(
        &self,
        session: String,
        id: String,
        name: String,
        bytes: Vec<u8>,
    ) -> Result<PreparedFile> {
        if !valid_id(&session) || !valid_id(&id) || !valid_file_name(&name) {
            return Err(Error::Invalid("Invalid file attachment."));
        }
        if bytes.len() > MAX_FILE_BYTES {
            return Err(Error::Invalid("File exceeds its attachment byte limit."));
        }
        let path = self.root.join(&session).join(&id).join(&name);
        tokio::task::spawn_blocking(move || {
            let reference = FileRef {
                id,
                name,
                path: path.to_str().ok_or_else(invalid)?.into(),
                byte_count: bytes.len(),
                sha256: format!("{:x}", Sha256::digest(&bytes)),
            };
            reference.validate()?;
            Ok(PreparedFile {
                session,
                reference,
                bytes,
            })
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub async fn put(
        &self,
        session: String,
        id: String,
        name: String,
        bytes: Vec<u8>,
    ) -> Result<FileRef> {
        self.put_prepared(self.prepare(session, id, name, bytes).await?)
            .await
    }
    pub(crate) async fn put_prepared(&self, prepared: PreparedFile) -> Result<FileRef> {
        let store = self.clone();
        tokio::task::spawn_blocking(move || -> Result<FileRef> {
            let PreparedFile {
                session,
                reference,
                bytes,
            } = prepared;
            store.check()?;
            let session = store.root.join(session);
            private_dir(&session)?;
            let directory = session.join(&reference.id);
            // Never reuse an asset directory, including interrupted uploads.
            fs::DirBuilder::new().mode(0o700).create(&directory)?;
            let path = directory.join(&reference.name);
            let staging = store.root.join(format!(".{}.tmp", new_id()));
            let mut published = false;
            let result = (|| -> Result<FileRef> {
                let mut file = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o400)
                    .open(&path)?;
                file.write_all(&bytes)?;
                file.sync_all()?;
                File::open(&directory)?.sync_all()?;
                File::open(&session)?.sync_all()?;
                let mut index = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&staging)?;
                index.write_all(&serde_json::to_vec(&reference).map_err(|_| invalid())?)?;
                index.sync_all()?;
                store.check()?;
                publish_manifest(&staging, &store.index(&reference.id)?)?;
                published = true;
                File::open(&store.root)?.sync_all()?;
                Ok(reference)
            })();
            if !published {
                let _ = fs::remove_file(staging);
                let _ = fs::remove_file(path);
                let _ = fs::remove_dir(directory);
                let _ = fs::remove_dir(session);
            }
            // After publication, retain an uncertain upload under its reserved ownership.
            result
        })
        .await
        .map_err(|_| Error::Storage)?
        .map_err(|_| Error::Storage)
    }
    pub async fn delete(&self, ids: Vec<String>) -> Result<()> {
        let store = self.clone();
        tokio::task::spawn_blocking(move || {
            store.check()?;
            for id in ids {
                match fs::symlink_metadata(store.index(&id)?) {
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                    Err(e) => return Err(e.into()),
                    Ok(_) => {}
                }
                // Retain the index until payload and directory removals are durable.
                // An explicit retry may find any prefix of those removals committed.
                let reference = store.read(&id, true)?;
                let path = Path::new(&reference.path);
                match fs::remove_file(path) {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e.into()),
                }
                let directory = path.parent().ok_or_else(invalid)?;
                match fs::remove_dir(directory) {
                    Ok(()) => {}
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e.into()),
                }
                let session = directory.parent().ok_or_else(invalid)?;
                match OpenOptions::new()
                    .read(true)
                    .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                    .open(session)
                {
                    Ok(directory) => directory.sync_all()?,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e.into()),
                }
                // Other assets can keep the originating session directory alive.
                match fs::remove_dir(session) {
                    Ok(()) => {}
                    Err(e)
                        if matches!(
                            e.kind(),
                            std::io::ErrorKind::NotFound | std::io::ErrorKind::DirectoryNotEmpty
                        ) => {}
                    Err(e) => return Err(e.into()),
                }
                File::open(&store.root)?.sync_all()?;
                fs::remove_file(store.index(&id)?)?;
            }
            File::open(&store.root)?.sync_all()?;
            Ok(())
        })
        .await
        .map_err(|_| Error::Internal)?
    }
}

#[async_trait::async_trait]
impl AudioReader for FileStore {
    async fn load_audio(&self, file: &FileRef) -> Result<AudioInput> {
        file.validate()?;
        let media_type = audio_media_type(&file.name).ok_or(Error::Invalid(
            "Unsupported audio attachment. Use WAV, MP3 or M4A.",
        ))?;
        let store = self.clone();
        let owned = file.clone();
        tokio::task::spawn_blocking(move || {
            let bytes = store.read_owned_bytes(OwnedRead::Audio(&owned))?;
            AudioInput::from_verified_bytes(media_type, &bytes)
        })
        .await
        .map_err(|_| Error::Internal)?
    }
}

/// Move the complete index into place without replacing an earlier upload. Linking
/// then unlinking leaves a visible (and, after a crash, persistent) staging alias.
fn publish_manifest(staged: &Path, index: &Path) -> Result<()> {
    let staged = CString::new(staged.as_os_str().as_encoded_bytes()).map_err(|_| invalid())?;
    let index = CString::new(index.as_os_str().as_encoded_bytes()).map_err(|_| invalid())?;
    // SAFETY: both paths are live, NUL-terminated strings for the duration of the call.
    #[cfg(target_os = "macos")]
    let result = unsafe { libc::renamex_np(staged.as_ptr(), index.as_ptr(), libc::RENAME_EXCL) };
    #[cfg(target_os = "linux")]
    let result = unsafe {
        libc::renameat2(
            libc::AT_FDCWD,
            staged.as_ptr(),
            libc::AT_FDCWD,
            index.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if result != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(())
}

/// All names are validated single components from a manifest or an owned reference.
fn open_private_at(parent: &File, name: &str, directory: bool) -> Result<(File, Metadata)> {
    let name = CString::new(name).map_err(|_| invalid())?;
    let flags = libc::O_RDONLY
        | libc::O_CLOEXEC
        | libc::O_NOFOLLOW
        | libc::O_NONBLOCK
        | libc::O_NOCTTY
        | if directory { libc::O_DIRECTORY } else { 0 };
    // SAFETY: parent and name remain valid for openat; File takes sole ownership on success.
    let fd = unsafe { libc::openat(parent.as_raw_fd(), name.as_ptr(), flags) };
    if fd < 0 {
        return Err(invalid());
    }
    let file = unsafe { File::from_raw_fd(fd) };
    let m = file.metadata()?;
    let expected_kind = if directory { m.is_dir() } else { m.is_file() };
    if !expected_kind || m.uid() != unsafe { libc::getuid() } || m.mode() & 0o077 != 0 {
        return Err(invalid());
    }
    Ok((file, m))
}

#[cfg(test)]
mod session_file_tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[tokio::test]
    async fn session_reader_enforces_text_bounds_without_restricting_uploads() {
        let temp = tempfile::tempdir().unwrap();
        let store = FileStore::open(temp.path().join("files")).await.unwrap();
        for (name, bytes, valid) in [
            ("README", vec![], true),
            (
                "notes.txt",
                "é".repeat(MAX_SESSION_FILE_BYTES / 2).into_bytes(),
                true,
            ),
            ("notes.txt", vec![b'x'; MAX_SESSION_FILE_BYTES + 1], false),
            ("figure.html", b" \n".to_vec(), false),
            ("notes.txt", vec![0], false),
            ("notes.txt", vec![0xff], false),
            ("uploaded name.txt", vec![], false),
        ] {
            let version = store
                .put(new_id(), new_id(), name.into(), bytes.clone())
                .await
                .unwrap();
            let loaded = store
                .load_session_file(SessionFileRef {
                    name: version.name,
                    revision: version.sha256,
                    file_id: version.id,
                })
                .await;
            if valid {
                assert_eq!(loaded.unwrap().as_bytes(), bytes);
            } else {
                assert!(loaded.is_err(), "{name}");
            }
        }
    }

    #[tokio::test]
    async fn read_rejects_replaced_links_manifests_and_same_length_corruption() {
        let temp = tempfile::tempdir().unwrap();
        let store = FileStore::open(temp.path().join("files")).await.unwrap();
        let file = store
            .put(
                new_id(),
                new_id(),
                "figure.html".into(),
                b"<p>OK</p>".to_vec(),
            )
            .await
            .unwrap();
        let owned = SessionFileRef {
            name: file.name.clone(),
            file_id: file.id.clone(),
            revision: file.sha256.clone(),
        };
        let path = Path::new(&file.path);
        let index = store.index(&file.id).unwrap();
        let moved = temp.path().join("moved");
        // Even a symlink to the correct bytes must fail, at any level of the walk.
        for entry in [
            &index,
            path,
            path.parent().unwrap(),
            path.parent().unwrap().parent().unwrap(),
        ] {
            fs::rename(entry, &moved).unwrap();
            symlink(&moved, entry).unwrap();
            assert!(store.load_session_file(owned.clone()).await.is_err());
            fs::remove_file(entry).unwrap();
            fs::rename(&moved, entry).unwrap();
        }
        // Older writers could leave a staging hard link after publication. Text
        // still checks the pinned manifest and payload, not their link counts.
        fs::hard_link(&index, store.root.join(format!(".{}.tmp", new_id()))).unwrap();
        fs::hard_link(path, &moved).unwrap();
        assert_eq!(
            store.load_session_file(owned.clone()).await.unwrap(),
            "<p>OK</p>"
        );
        let mut bad = file.clone();
        bad.byte_count += 1;
        fs::write(&index, serde_json::to_vec(&bad).unwrap()).unwrap();
        assert!(store.load_session_file(owned.clone()).await.is_err());
        fs::write(&index, serde_json::to_vec(&file).unwrap()).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
        fs::write(path, b"<p>NO</p>").unwrap();
        assert!(store.load_session_file(owned).await.is_err());
    }
}
