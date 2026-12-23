//! Shared input boundary for inspection and image edits. Never give a URL or
//! pathname to a decoder, and never publish a temporary download as a result.
use crate::{
    Result, check_cancel,
    content_fetch::{download_to, public_url},
    core::{ImageInput, ToolContext, new_id},
    storage::unchanged,
    tools::{blocking, failure},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use std::{
    fs::{self, File, Metadata, OpenOptions},
    io::Read,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::PathBuf,
};
use tokio_util::sync::CancellationToken;

pub enum Source {
    Local(MediaFile),
    Url(String),
}

impl Source {
    pub fn resolve(text: &str, context: &ToolContext) -> Result<Self> {
        check_cancel(&context.cancel)?;
        if text.contains("://") {
            // Validate syntax before approval, but defer all network I/O.
            public_url(text)?;
            return Ok(Self::Url(text.into()));
        }
        let path = context.resolve_path(text, false)?;
        Ok(Self::Local(MediaFile::open(
            path,
            context.shell_enabled,
            None,
        )?))
    }

    pub async fn open(self, cancel: &CancellationToken) -> Result<MediaFile> {
        check_cancel(cancel)?;
        match self {
            Self::Local(file) => Ok(file),
            Self::Url(url) => {
                let scratch = Scratch::new()?;
                let path = scratch.0.join("media");
                download_to(&url, &path, cancel).await?;
                check_cancel(cancel)?;
                MediaFile::open(path, false, Some(scratch))
            }
        }
    }
}

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Result<Self> {
        let path = std::env::temp_dir().join(format!("exec-media-{}", new_id()));
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .map_err(|e| failure(format!("Create media download directory: {e}")))?;
        Ok(Self(path))
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub struct MediaFile {
    pub(super) file: File,
    before: Metadata,
    path: PathBuf,
    _scratch: Option<Scratch>,
}

impl MediaFile {
    fn open(path: PathBuf, follow: bool, scratch: Option<Scratch>) -> Result<Self> {
        let error = |e| failure(format!("Open media {}: {e}", path.display()));
        let checked = fs::metadata(&path).map_err(error)?;
        if !checked.is_file() {
            return Err(failure(format!("Not a regular file: {}", path.display())));
        }
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(
                libc::O_NONBLOCK | libc::O_NOCTTY | if follow { 0 } else { libc::O_NOFOLLOW },
            )
            .open(&path)
            .map_err(error)?;
        let before = file.metadata().map_err(error)?;
        if !unchanged(&checked, &before) {
            return Err(failure("Media changed while opening."));
        }
        Ok(Self {
            file,
            before,
            path,
            _scratch: scratch,
        })
    }

    pub(super) fn verify_read(&self) -> Result<()> {
        if !unchanged(&self.before, &self.file.metadata()?)
            || !self
                .path
                .metadata()
                .is_ok_and(|m| unchanged(&self.before, &m))
        {
            return Err(failure("Media changed during reading."));
        }
        Ok(())
    }

    pub async fn image(
        self,
        remaining: &mut usize,
        cancel: &CancellationToken,
    ) -> Result<(ImageInput, u32, u32)> {
        check_cancel(cancel)?;
        let limit = *remaining;
        let (input, width, height, size) = blocking(move || {
            let too_large = || failure("Input images exceed 32 MiB combined.");
            if self.before.len() > limit as u64 {
                return Err(too_large());
            }
            let mut bytes = Vec::with_capacity(self.before.len() as usize);
            (&self.file).take(limit as u64 + 1).read_to_end(&mut bytes)
                .map_err(|e| failure(format!("Read image: {e}")))?;
            if bytes.len() > limit {
                return Err(too_large());
            }
            self.verify_read()?;
            let (mime, width, height) = crate::images::validate_source_image(&bytes).map_err(|_| {
                failure("Expected a non-animated PNG or JPEG up to 32 megapixels and 8192 pixels per side.")
            })?;
            let input = ImageInput {
                media_type: mime.into(),
                base64: STANDARD.encode(&bytes),
            };
            Ok((input, width, height, bytes.len()))
        }).await?;
        check_cancel(cancel)?;
        *remaining -= size;
        Ok((input, width, height))
    }
}
