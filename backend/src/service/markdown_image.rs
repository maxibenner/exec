//! Read-only Markdown images. No asset or conversation state is created.
use super::{ApiError, ApiResult, Host, LoopbackPeer, body_with_limit, identifier};
use crate::{
    Error, Result, check_cancel,
    content_fetch::{ContentFetcher, public_url},
    core::{Conversation, ImageData, MAX_IMAGE_BYTES},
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
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Input {
        source: String,
    }
    let input: Input = body_with_limit(request, cancel, 32 * 1024).await?;
    deliver(
        host,
        id,
        input.source,
        ImageResponse::Desktop,
        cancel,
        |conversation, _| Some(conversation.workspace()),
    )
    .await
}

/// The two routes have different authority, but share the queue, file and URL
/// readers, validation, and response lifetime. Check policy *after* waiting so
/// a queued read cannot outlive revocation or a cleared message.
pub(super) async fn deliver(
    host: &Host,
    cid: &str,
    source: String,
    output: ImageResponse,
    cancel: &CancellationToken,
    authorize: impl FnOnce(&Conversation, &str) -> Option<String>,
) -> ApiResult<Response<Body>> {
    let reads = &host.markdown_images;
    let permit = tokio::select! { biased;
        _ = cancel.cancelled() => return Err(ApiError::rejected(408, "Request interrupted.")),
        permit = reads.slots.clone().acquire_owned() => permit.map_err(|_| Error::Closed)?,
    };
    let conversation = host.options.manager.get(cid)?;
    let missing = || ApiError::rejected(404, "Message image unavailable.");
    let workspace = authorize(&conversation, &source).ok_or_else(missing)?;
    let input = if let Some(id) = source.strip_prefix("asset:") {
        identifier(id)?;
        let id = id.to_ascii_lowercase();
        if matches!(output, ImageResponse::Dimensions) {
            let image = conversation.downloadable_image(&id).ok_or_else(missing)?;
            return Ok(bounded_json(dimensions(image.width, image.height)?, permit));
        }
        Source::Native(
            conversation
                .download_image(&id)
                .await?
                .ok_or_else(missing)?,
        )
    } else if is_https(&source) {
        if source.contains('\\') || public_url(&source).is_err() {
            return Err(ApiError::rejected(
                400,
                "Use a public HTTPS image URL without credentials on port 443.",
            ));
        }
        if matches!(output, ImageResponse::Dimensions) {
            // No DNS, HEAD or redirects just to lay out a remote image.
            return Ok(bounded_json(b"{}".to_vec(), permit));
        }
        let bytes = reads
            .fetcher
            .fetch_image(&source, cancel)
            .await
            .map_err(|err| match err {
                Error::Cancelled => ApiError::uncertain(408, "Request interrupted."),
                Error::Tool(message) if matches!(output, ImageResponse::Desktop) => {
                    ApiError::uncertain(502, message)
                }
                _ => ApiError::uncertain(502, "Image download failed."),
            })?;
        Source::Downloaded(bytes)
    } else {
        Source::Local(reads.local_path(
            &source,
            Path::new(&workspace),
            &conversation.session_dir(),
        )?)
    };
    let (json, permit) =
        encode_with_permit(permit, cancel, move |token| input.encode(output, &token))
            .await
            .map_err(|error| match error {
                Error::Cancelled => ApiError::uncertain(408, "Request interrupted."),
                Error::Invalid(message) => ApiError::rejected(400, message),
                other => other.into(),
            })?;
    Ok(bounded_json(json, permit))
}

fn dimensions(width: u32, height: u32) -> Result<Vec<u8>> {
    Ok(serde_json::to_vec(
        &serde_json::json!({"width":width,"height":height}),
    )?)
}

fn bounded_json(json: Vec<u8>, permit: OwnedSemaphorePermit) -> Response<Body> {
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
    workspace_tools: bool,
    pub(super) fetcher: ContentFetcher,
    slots: Arc<Semaphore>,
}

impl MarkdownImages {
    pub(super) fn new(workspace_tools: bool) -> Self {
        Self {
            workspace_tools,
            fetcher: ContentFetcher::default(),
            slots: Arc::new(Semaphore::new(2)),
        }
    }

    /// Both clients send the once-decoded path. Markdown is not a shell:
    /// even absolute paths have to stay under one of the selected roots.
    fn local_path(&self, text: &str, workspace: &Path, session: &Path) -> Result<PathBuf> {
        if text.is_empty()
            || text.chars().any(char::is_control)
            || text.contains('\\')
            || text.ends_with('/')
            || text.ends_with("/.")
            || text.contains("//")
            || reqwest::Url::parse(text).is_ok()
        {
            return Err(Error::Invalid("Invalid image path."));
        }
        let text = text.strip_prefix("./").unwrap_or(text);
        let cwd = if workspace.as_os_str().is_empty() {
            session
        } else {
            workspace
        };
        let path = if let Some(relative) = text.strip_prefix("$SESSION/") {
            session.join(relative)
        } else if let Some(relative) = text.strip_prefix("$WORKSPACE/") {
            workspace.join(relative)
        } else {
            cwd.join(text)
        };
        let in_session = session.is_absolute() && path.starts_with(session);
        let in_workspace =
            self.workspace_tools && workspace.is_absolute() && path.starts_with(workspace);
        if !(in_session || in_workspace)
            || path.components().any(|part| part == Component::ParentDir)
        {
            return Err(Error::Invalid(
                "Image path outside the session or workspace.",
            ));
        }
        Ok(path)
    }
}

enum Source {
    Local(PathBuf),
    Downloaded(Vec<u8>),
    Native(ImageData),
}

impl Source {
    fn encode(self, output: ImageResponse, cancel: &CancellationToken) -> Result<Vec<u8>> {
        let bytes = match self {
            Self::Native(pixels) => {
                let image = pixels.image;
                return output.encode(&image.media_type, image.width, image.height, || {
                    pixels.base64
                });
            }
            Self::Local(path) => read_local(&path, cancel).map_err(|error| match error {
                Error::Internal => {
                    Error::Invalid("Could not read the image as a regular file without symlinks.")
                }
                other => other,
            })?,
            Self::Downloaded(bytes) => bytes,
        };
        check_cancel(cancel)?;
        let (media, width, height) = validate_image(&bytes).map_err(|_| {
            Error::Invalid("Image must be a valid non-animated PNG or JPEG within image limits.")
        })?;
        check_cancel(cancel)?;
        output.encode(media, width, height, || STANDARD.encode(bytes))
    }
}

/// The blocking worker retains its slot even if the request stops awaiting it.
/// On success the same permit follows the encoded bytes into the response body.
async fn encode_with_permit(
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

impl ImageResponse {
    fn encode(
        self,
        media_type: &str,
        width: u32,
        height: u32,
        base64: impl FnOnce() -> String,
    ) -> Result<Vec<u8>> {
        #[derive(Serialize)]
        struct Desktop {
            base64: String,
        }
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct Full<'a> {
            data: String,
            media_type: &'a str,
            width: u32,
            height: u32,
        }
        Ok(match self {
            Self::Desktop => serde_json::to_vec(&Desktop { base64: base64() })?,
            Self::Dimensions => return dimensions(width, height),
            Self::Full => serde_json::to_vec(&Full {
                data: base64(),
                media_type,
                width,
                height,
            })?,
        })
    }
}

pub(super) fn is_https(text: &str) -> bool {
    text.get(..8)
        .is_some_and(|s| s.eq_ignore_ascii_case("https://"))
}

fn read_local(absolute: &Path, cancel: &CancellationToken) -> Result<Vec<u8>> {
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
            return read_regular(&directory, &name, cancel);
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

fn read_regular(directory: &File, name: &CStr, cancel: &CancellationToken) -> Result<Vec<u8>> {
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
    if !before.is_file() || before.len() > MAX_IMAGE_BYTES as u64 {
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
