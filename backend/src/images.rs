//! Native image encoding and decoding at the session boundary.
use crate::{Error, Result, core::*};
use base64::{Engine, engine::general_purpose::STANDARD as B64};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, Metadata, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::PathBuf,
    sync::Arc,
};
#[derive(Clone)]
pub struct ImageStore {
    root: PathBuf,
    identity: Arc<Metadata>,
    parent: Option<PathBuf>,
    validation: Arc<tokio::sync::Semaphore>,
}
/// Fully decoded and validated, but not yet owned or published on disk.
pub(crate) struct PreparedImage {
    image: ImageRef,
    bytes: Vec<u8>,
}
fn failure() -> Error {
    Error::Invalid("Image storage is unavailable or image data is invalid.")
}
pub(crate) fn validate_image(bytes: &[u8]) -> Result<(&'static str, u32, u32)> {
    inspect(bytes, ImageUse::Tool)
}
pub(crate) fn validate_source_image(bytes: &[u8]) -> Result<(&'static str, u32, u32)> {
    inspect(bytes, ImageUse::PublishedSource)
}
#[derive(Clone, Copy)]
enum ImageUse {
    Message,
    Tool,
    PublishedSource,
}
fn inspect(bytes: &[u8], usage: ImageUse) -> Result<(&'static str, u32, u32)> {
    let byte_limit = match usage {
        ImageUse::Message => MAX_MESSAGE_IMAGE_BYTES,
        ImageUse::Tool => MAX_IMAGE_BYTES,
        ImageUse::PublishedSource => crate::content_fetch::SOURCE_IMAGE_LIMIT,
    };
    if bytes.is_empty() || bytes.len() > byte_limit {
        return Err(failure());
    }
    let format = image::guess_format(bytes).map_err(|_| failure())?;
    if format == image::ImageFormat::Png
        && image::codecs::png::PngDecoder::new(std::io::Cursor::new(bytes))
            .map_err(|_| failure())?
            .is_apng()
            .map_err(|_| failure())?
    {
        return Err(failure());
    }
    let media = match format {
        image::ImageFormat::Png => "image/png",
        image::ImageFormat::Jpeg => "image/jpeg",
        _ => return Err(failure()),
    };
    let mut reader = image::ImageReader::with_format(std::io::Cursor::new(bytes), format);
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(MAX_MESSAGE_IMAGE_SIDE);
    limits.max_image_height = Some(MAX_MESSAGE_IMAGE_SIDE);
    limits.max_alloc = Some(256 * 1024 * 1024);
    reader.limits(limits);
    let (width, height) = image::ImageReader::with_format(std::io::Cursor::new(bytes), format)
        .into_dimensions()
        .map_err(|_| failure())?;
    if width > MAX_MESSAGE_IMAGE_SIDE
        || height > MAX_MESSAGE_IMAGE_SIDE
        || (!matches!(usage, ImageUse::Message)
            && u64::from(width) * u64::from(height) > MAX_TOOL_IMAGE_PIXELS)
    {
        return Err(failure());
    }
    let decoded = reader.decode().map_err(|_| failure())?;
    if decoded.width() != width || decoded.height() != height {
        return Err(failure());
    }
    Ok((media, width, height))
}
fn describe(id: String, name: String, bytes: &[u8], usage: ImageUse) -> Result<ImageRef> {
    let (media, width, height) = inspect(bytes, usage)?;
    let image = ImageRef {
        id,
        name,
        media_type: media.into(),
        width,
        height,
        byte_count: bytes.len(),
        sha256: format!("{:x}", Sha256::digest(bytes)),
    };
    image.validate()?;
    Ok(image)
}
impl ImageStore {
    pub async fn open(root: PathBuf) -> Result<Arc<Self>> {
        tokio::task::spawn_blocking(move || {
            if !root.is_absolute() {
                return Err(failure());
            }
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&root)?;
            let info = fs::symlink_metadata(&root)?;
            if !info.is_dir() || info.mode() & 0o077 != 0 || info.uid() != unsafe { libc::getuid() }
            {
                return Err(failure());
            }
            Ok(Arc::new(Self {
                root,
                identity: Arc::new(info),
                parent: None,
                validation: Arc::new(tokio::sync::Semaphore::new(2)),
            }))
        })
        .await
        .map_err(|_| failure())?
    }
    pub fn for_session(&self, id: &str) -> Self {
        assert!(valid_id(id));
        Self {
            root: self.root.join(id).join("images"),
            parent: Some(self.root.clone()),
            ..self.clone()
        }
    }
    fn check(&self, create: bool) -> Result<()> {
        if let Some(base) = &self.parent {
            if !crate::storage::same_file(&fs::symlink_metadata(base)?, &self.identity) {
                return Err(failure());
            }
            for path in [self.root.parent().unwrap(), &self.root] {
                if create {
                    match fs::DirBuilder::new().mode(0o700).create(path) {
                        Ok(()) => (),
                        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => (),
                        Err(e) => return Err(e.into()),
                    }
                }
                let m = fs::symlink_metadata(path)?;
                if !m.is_dir() || m.uid() != unsafe { libc::getuid() } || m.mode() & 0o077 != 0 {
                    return Err(failure());
                }
            }
            return Ok(());
        }
        let info = fs::symlink_metadata(&self.root)?;
        if !info.is_dir()
            || info.mode() & 0o077 != 0
            || !crate::storage::same_file(&info, &self.identity)
        {
            return Err(failure());
        }
        Ok(())
    }
    // A UUID owns only one filename, even if two writers submit different formats.
    fn lock_directory(&self) -> Result<File> {
        self.check(false)?;
        let directory = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(&self.root)?;
        directory.lock()?;
        self.check(false)?;
        Ok(directory)
    }
    fn existing_path(&self, id: &str) -> Result<Option<PathBuf>> {
        if !valid_id(id) {
            return Err(failure());
        }
        let mut found = None;
        for extension in ["png", "jpg"] {
            let path = self.root.join(format!("{id}.{extension}"));
            match fs::symlink_metadata(&path) {
                Ok(info)
                    if found.is_none()
                        && info.is_file()
                        && info.uid() == unsafe { libc::getuid() } =>
                {
                    found = Some(path);
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                _ => return Err(failure()),
            }
        }
        Ok(found)
    }
    fn asset_path(&self, image: &ImageRef) -> Result<PathBuf> {
        let extension = match image.media_type.as_str() {
            "image/png" => "png",
            "image/jpeg" => "jpg",
            _ => return Err(failure()),
        };
        Ok(self.root.join(format!("{}.{extension}", image.id)))
    }
    pub(crate) async fn prepare(
        &self,
        id: String,
        name: String,
        bytes: Vec<u8>,
    ) -> Result<PreparedImage> {
        self.prepare_for(id, name, bytes, ImageUse::Message).await
    }
    async fn prepare_for(
        &self,
        id: String,
        name: String,
        bytes: Vec<u8>,
        usage: ImageUse,
    ) -> Result<PreparedImage> {
        // Queue before scheduling decoder work.
        // The worker retains capacity even if its caller goes away.
        let permit = self
            .validation
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| Error::Busy)?;
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let image = describe(id, name, &bytes, usage)?;
            Ok(PreparedImage { image, bytes })
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub async fn put(&self, id: String, name: String, bytes: Vec<u8>) -> Result<ImageRef> {
        self.put_prepared(self.prepare_for(id, name, bytes, ImageUse::Tool).await?)
            .await
    }
    pub(crate) async fn put_prepared(&self, prepared: PreparedImage) -> Result<ImageRef> {
        let store = self.clone();
        tokio::task::spawn_blocking(move || -> Result<ImageRef> {
            let PreparedImage { image, bytes } = prepared;
            store.check(true)?;
            let path = store.asset_path(&image)?;
            // Publish only a fully synced immutable file. Interrupted staging is never promoted.
            let temp = store.root.join(format!(".{}.tmp", new_id()));
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&temp)?;
            let result = (|| {
                file.write_all(&bytes)?;
                file.sync_all()?;
                let directory = store.lock_directory()?;
                if store.existing_path(&image.id)?.is_some() {
                    return Err(failure());
                }
                fs::hard_link(&temp, &path)?;
                directory.sync_all()?;
                Ok(image)
            })();
            let _ = fs::remove_file(temp);
            result
        })
        .await
        .map_err(|_| Error::Storage)?
        // Once publication starts, failure does not prove that no write occurred.
        .map_err(|_| Error::Storage)
    }
    pub async fn read(&self, id: &str) -> Result<ImageData> {
        let permit = self
            .validation
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| failure())?;
        let store = self.clone();
        let id = id.to_owned();
        tokio::task::spawn_blocking(move || {
            let _permit = permit;
            let directory = store.lock_directory()?;
            let path = store.existing_path(&id)?.ok_or_else(failure)?;
            let file = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&path)?;
            drop(directory);
            let before = file.metadata()?;
            if !before.is_file()
                || before.mode() & 0o077 != 0
                || before.uid() != unsafe { libc::getuid() }
                || before.len() > MAX_MESSAGE_IMAGE_BYTES as u64
            {
                return Err(failure());
            }
            let mut bytes = Vec::new();
            (&file)
                .take(MAX_MESSAGE_IMAGE_BYTES as u64 + 1)
                .read_to_end(&mut bytes)?;
            if !crate::storage::unchanged(&before, &file.metadata()?) {
                return Err(failure());
            }
            let image = describe(id, "Image".into(), &bytes, ImageUse::Message)?;
            if store.asset_path(&image)? != path {
                return Err(failure());
            }
            Ok(ImageData {
                image,
                base64: B64.encode(bytes),
            })
        })
        .await
        .map_err(|_| failure())?
    }
    pub async fn delete(&self, ids: Vec<String>) -> Result<()> {
        let store = self.clone();
        tokio::task::spawn_blocking(move || {
            let directory = store.lock_directory()?;
            for id in ids {
                if let Some(path) = store.existing_path(&id)? {
                    fs::remove_file(path)?;
                }
            }
            directory.sync_all()?;
            Ok(())
        })
        .await
        .map_err(|_| failure())?
    }
}
#[async_trait::async_trait]
impl ImageReader for ImageStore {
    async fn load(&self, image: &ImageRef) -> Result<ImageInput> {
        image.validate()?;
        let data = self.read(&image.id).await?;
        if data.image.sha256 != image.sha256
            || data.image.width != image.width
            || data.image.height != image.height
            || data.image.media_type != image.media_type
            || data.image.byte_count != image.byte_count
        {
            return Err(failure());
        }
        Ok(ImageInput {
            media_type: image.media_type.clone(),
            base64: data.base64,
        })
    }
}
pub fn decode_base64(value: &str) -> Result<Vec<u8>> {
    decode_base64_with_limit(value, MAX_IMAGE_BYTES)
}
pub(crate) fn decode_base64_with_limit(value: &str, limit: usize) -> Result<Vec<u8>> {
    if value.len() > limit.div_ceil(3) * 4 {
        return Err(failure());
    }
    let bytes = B64.decode(value).map_err(|_| failure())?;
    if bytes.len() > limit {
        return Err(failure());
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn preparation_queues_decode_work_before_writing() {
        let root = tempfile::tempdir().unwrap();
        let store = ImageStore::open(root.path().join("images")).await.unwrap();
        let permits = store
            .validation
            .clone()
            .acquire_many_owned(2)
            .await
            .unwrap();
        let result = tokio::time::timeout(
            std::time::Duration::from_millis(100),
            store.prepare(new_id(), "image.png".into(), vec![]),
        )
        .await;
        assert!(result.is_err());
        drop(permits);
        assert!(matches!(
            store.prepare(new_id(), "image.png".into(), vec![]).await,
            Err(Error::Invalid(_))
        ));
        assert_eq!(fs::read_dir(&store.root).unwrap().count(), 0);
    }
}
