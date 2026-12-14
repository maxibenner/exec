//! Read-only Markdown images. No asset or conversation state is created.
use super::{ApiError, ApiResult, Host, LoopbackPeer, body_with_limit, identifier};
use crate::{
    Error, Result, check_cancel,
    content_fetch::{ContentFetcher, public_url},
    core::MAX_IMAGE_BYTES,
    images::validate_image,
    storage::unchanged,
};
use axum::{
    body::Body,
    http::{Request, Response},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use std::{
    ffi::{CStr, CString},
    fs::File,
    io::{self, Read},
    mem::MaybeUninit,
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::ffi::OsStrExt,
    },
    path::{Component, Path, PathBuf},
    sync::Arc,
};
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio_util::sync::CancellationToken;

pub(super) async fn read_response(
    host: &Host,
    id: &str,
    request: Request<Body>,
    cancel: &CancellationToken,
) -> ApiResult<Response<Body>> {
    if request.extensions().get::<LoopbackPeer>().is_none() || !host.options.access.has_api_token()
    {
        return Err(ApiError::rejected(
            403,
            "Markdown images require an authenticated local desktop connection.",
        ));
    }
    identifier(id)?;
    let permit = host
        .markdown_images
        .admit()
        .map_err(|_| ApiError::rejected(503, "Markdown image capacity is full."))?;
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Input {
        source: String,
    }
    let input: Input = body_with_limit(request, cancel, 32 * 1024).await?;
    let workspace = host.options.manager.conversation_workspace(id)?;
    let (json, permit) = host
        .markdown_images
        .load(
            input.source,
            workspace,
            cancel,
            permit,
            ImageResponse::Desktop,
        )
        .await
        .map_err(|error| match error {
            Error::Cancelled => ApiError::rejected(408, "Request interrupted."),
            Error::Invalid(message) => ApiError::rejected(400, message),
            Error::Tool(message) => ApiError::uncertain(502, message),
            other => other.into(),
        })?;
    Ok(bounded_json(json, permit))
}

pub(super) fn bounded_json(json: Vec<u8>, permit: OwnedSemaphorePermit) -> Response<Body> {
    // Keep capacity until the client consumes the response (or disconnects).
    let length = json.len();
    let json = bytes::Bytes::from(json);
    let chunks = async_stream::stream! {
        let _permit = permit;
        for offset in (0..length).step_by(64 * 1024) {
            yield Ok::<_, std::io::Error>(json.slice(offset..(offset + 64 * 1024).min(length)));
        }
    };
    Response::builder()
        .status(200)
        .header("Content-Type", "application/json")
        .header("Cache-Control", "no-store")
        .header("Content-Length", length)
        .body(Body::from_stream(chunks))
        .unwrap()
}

pub(super) struct MarkdownImages {
    pub(super) workspace_tools: bool,
    pub(super) fetcher: ContentFetcher,
    slots: Arc<Semaphore>,
    pub(super) stream_slots: Arc<Semaphore>,
}

impl MarkdownImages {
    pub(super) fn new(workspace_tools: bool) -> Self {
        Self {
            workspace_tools,
            fetcher: ContentFetcher::default(),
            slots: Arc::new(Semaphore::new(2)),
            stream_slots: Arc::new(Semaphore::new(2)),
        }
    }

    pub(super) fn admit(&self) -> Result<OwnedSemaphorePermit> {
        self.slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| Error::Busy)
    }

    pub(super) async fn load(
        &self,
        source: String,
        workspace: String,
        cancel: &CancellationToken,
        permit: OwnedSemaphorePermit,
        output: ImageResponse,
    ) -> Result<(Vec<u8>, OwnedSemaphorePermit)> {
        check_cancel(cancel)?;
        let source = Source::parse(source, self.workspace_tools && !workspace.is_empty())?;
        if matches!(
            (&source, output),
            (Source::Https(_), ImageResponse::Dimensions)
        ) {
            // No resolver, request (including HEAD), or redirect for passive layout.
            return Ok((b"{}".to_vec(), permit));
        }
        enum Input {
            Local(PathBuf),
            Downloaded(Vec<u8>),
        }
        let input = match source {
            Source::Https(url) => Input::Downloaded(self.fetcher.fetch_image(&url, cancel).await?),
            Source::Local(path) => Input::Local(path),
        };
        encode_with_permit(permit, cancel, move |worker_cancel| {
            let bytes = match input {
                Input::Local(path) => read_local(
                    &path,
                    Path::new(&workspace),
                    MAX_IMAGE_BYTES,
                    &worker_cancel,
                )
                .map_err(|error| match error {
                    Error::Internal => Error::Invalid(
                        "Could not read the image as a regular workspace file without symlinks.",
                    ),
                    other => other,
                })?,
                Input::Downloaded(bytes) => bytes,
            };
            check_cancel(&worker_cancel)?;
            let (media, width, height) = validate_image(&bytes).map_err(|_| {
                Error::Invalid(
                    "Image must be a valid non-animated PNG or JPEG within image limits.",
                )
            })?;
            check_cancel(&worker_cancel)?;
            #[derive(Serialize)]
            struct Payload {
                base64: String,
            }
            let json = match output {
                ImageResponse::Desktop => serde_json::to_vec(&Payload {
                    base64: STANDARD.encode(bytes),
                })?,
                ImageResponse::Dimensions => {
                    serde_json::to_vec(&serde_json::json!({"width":width,"height":height}))?
                }
                ImageResponse::Full => serde_json::to_vec(&ImagePayload {
                    data: STANDARD.encode(bytes),
                    media_type: media,
                    width,
                    height,
                })?,
            };
            Ok(json)
        })
        .await
    }
}

/// The blocking worker retains its slot even if the request stops awaiting it.
/// On success the same permit follows the encoded bytes into the response body.
pub(super) async fn encode_with_permit(
    permit: OwnedSemaphorePermit,
    cancel: &CancellationToken,
    encode: impl FnOnce(CancellationToken) -> Result<Vec<u8>> + Send + 'static,
) -> Result<(Vec<u8>, OwnedSemaphorePermit)> {
    let token = cancel.clone();
    let mut worker = tokio::task::spawn_blocking(move || {
        check_cancel(&token)?;
        let bytes = encode(token)?;
        Ok((bytes, permit))
    });
    tokio::select! { biased;
        _ = cancel.cancelled() => {
            worker.abort();
            Err(Error::Cancelled)
        }
        result = &mut worker => result.map_err(|_| Error::Internal)?,
    }
}

#[derive(Clone, Copy)]
pub(super) enum ImageResponse {
    Desktop,
    Dimensions,
    Full,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ImagePayload<'a> {
    pub data: String,
    pub media_type: &'a str,
    pub width: u32,
    pub height: u32,
}

pub(super) fn is_https(text: &str) -> bool {
    text.get(..8)
        .is_some_and(|s| s.eq_ignore_ascii_case("https://"))
}

enum Source {
    Https(String),
    Local(PathBuf),
}

impl Source {
    fn parse(text: String, workspace_tools: bool) -> Result<Self> {
        if text.is_empty() || text.len() > 4096 || text.chars().any(char::is_control) {
            return Err(Error::Invalid("Invalid image source."));
        }
        let invalid_url =
            || Error::Invalid("Use a public HTTPS image URL without credentials on port 443.");
        if is_https(&text) {
            if text.contains('\\') {
                return Err(invalid_url());
            }
            public_url(&text).map_err(|_| invalid_url())?;
            return Ok(Self::Https(text));
        }
        let path = PathBuf::from(&text);
        if path.is_absolute()
            || text.contains('\\')
            || text.ends_with('/')
            || text.ends_with("/.")
            || path.file_name().is_none()
            || path.components().any(|part| part == Component::ParentDir)
        {
            return Err(Error::Invalid(
                "Use a workspace-relative image file path without '..' or backslashes.",
            ));
        }
        if text.contains("://") || reqwest::Url::parse(&text).is_ok() {
            return Err(invalid_url());
        }
        if !workspace_tools {
            return Err(Error::Invalid(
                "Local Markdown images require workspace tools to be enabled.",
            ));
        }
        Ok(Self::Local(path))
    }
}

pub(super) fn read_local(
    path: &Path,
    workspace: &Path,
    limit: usize,
    cancel: &CancellationToken,
) -> Result<Vec<u8>> {
    check_cancel(cancel)?;
    if !workspace.is_absolute()
        || workspace
            .components()
            .any(|part| part == Component::ParentDir)
    {
        return Err(Error::Invalid(
            "Local Markdown images require an absolute workspace directory.",
        ));
    }
    if path.is_absolute() || path.components().any(|part| part == Component::ParentDir) {
        return Err(Error::Invalid("Invalid workspace-relative path."));
    }
    let absolute = workspace.join(path);

    // Walk using directory descriptors from /, not by re-opening a path that
    // was previously checked. No intermediate or final symlink is followed.
    let mut directory = File::open("/")?;
    let mut components = absolute.components().skip(1).peekable();
    while let Some(part) = components.next() {
        check_cancel(cancel)?;
        let Component::Normal(name) = part else {
            return Err(Error::Invalid("Invalid image path."));
        };
        let name =
            CString::new(name.as_bytes()).map_err(|_| Error::Invalid("Invalid image path."))?;
        if components.peek().is_none() {
            return read_regular(&directory, &name, limit, cancel);
        }
        directory = open_at(&directory, &name, libc::O_DIRECTORY)?;
    }
    Err(Error::Invalid("Image source must be a regular file."))
}

fn open_at(directory: &File, name: &CStr, flags: libc::c_int) -> io::Result<File> {
    // SAFETY: the directory descriptor and NUL-terminated name live for the call.
    let descriptor = unsafe {
        libc::openat(
            directory.as_raw_fd(),
            name.as_ptr(),
            flags | libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if descriptor < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: this freshly opened descriptor is transferred to File exactly once.
    Ok(unsafe { File::from_raw_fd(descriptor) })
}

fn read_regular(
    directory: &File,
    name: &CStr,
    limit: usize,
    cancel: &CancellationToken,
) -> Result<Vec<u8>> {
    let invalid = || Error::Invalid("Source must be a regular file within the size limit.");
    let mut stat = MaybeUninit::<libc::stat>::uninit();
    // SAFETY: the live directory and name are borrowed; fstatat writes to stat on success.
    let status = unsafe {
        libc::fstatat(
            directory.as_raw_fd(),
            name.as_ptr(),
            stat.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    if status != 0 {
        return Err(io::Error::last_os_error().into());
    }
    // SAFETY: fstatat succeeded and initialized stat.
    if unsafe { stat.assume_init() }.st_mode & libc::S_IFMT != libc::S_IFREG {
        return Err(invalid());
    }
    check_cancel(cancel)?;
    // Also check the opened file: the final name may have been replaced since fstatat.
    let file = open_at(directory, name, libc::O_NONBLOCK | libc::O_NOCTTY)?;
    let before = file.metadata()?;
    if !before.is_file() || before.len() > limit as u64 {
        return Err(invalid());
    }
    let changed = || Error::Invalid("Image file changed during reading.");
    let mut reader = (&file).take(before.len() + 1);
    let mut bytes = Vec::with_capacity(before.len() as usize);
    let mut buffer = [0; 16 * 1024];
    loop {
        check_cancel(cancel)?;
        match reader.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) if bytes.len() + count <= before.len() as usize => {
                bytes.extend_from_slice(&buffer[..count])
            }
            Ok(_) => return Err(changed()),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error.into()),
        }
    }
    check_cancel(cancel)?;
    if bytes.len() as u64 != before.len() || !unchanged(&before, &file.metadata()?) {
        return Err(changed());
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests;
