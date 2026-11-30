use super::*;
use crate::{
    check_cancel,
    content_fetch::{ContentFetcher, public_url},
    images::ImageStore,
    storage::unchanged,
};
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
};
use tokio_util::sync::CancellationToken;

pub fn create_attach_image_tool(images: Arc<ImageStore>, workspace_tools: bool) -> Arc<dyn Tool> {
    create_attach_image_tool_with(images, workspace_tools, ContentFetcher::default())
}

pub fn create_attach_image_tool_with(
    images: Arc<ImageStore>,
    workspace_tools: bool,
    fetcher: ContentFetcher,
) -> Arc<dyn Tool> {
    Arc::new(AttachImage {
        images,
        workspace_tools,
        fetcher,
    })
}

struct AttachImage {
    images: Arc<ImageStore>,
    workspace_tools: bool,
    fetcher: ContentFetcher,
}

enum Source {
    Local { path: PathBuf, workspace: String },
    Https(String),
}

struct Import {
    images: Arc<ImageStore>,
    fetcher: ContentFetcher,
    source: Source,
    approval: String,
    resource: ResourceRef,
    cancel: CancellationToken,
}

#[async_trait]
impl Tool for AttachImage {
    fn definition(&self) -> ToolDefinition {
        let sources = if self.workspace_tools {
            "Use a workspace-relative file path, an absolute file path inside the workspace or backend temp directory (including standard temp aliases), or a public HTTPS image URL."
        } else {
            "Use a public HTTPS image URL. Local file imports are disabled on this backend."
        };
        ToolDefinition {
            name: "attach_image".into(),
            description: format!(
                "Import an image for display in the conversation. {sources} Accepts non-animated PNG or JPEG up to 8 MiB. HTTPS responses must be served as image/png or image/jpeg. Uses normal tool approval: manual mode asks before reading/downloading, while Auto authorizes the import. The image is stored as an immutable conversation asset and may sync to connected clients. HTTPS downloads contact the original host and may follow public redirects; never include credentials, secrets, or private data in URLs. {MARKDOWN_IMAGE_GUIDANCE} Never retry a denied, failed, or interrupted import without a new user request."
            ),
            parameters: schema(
                serde_json::json!({"source": {"type": "string", "description": sources}}),
                &["source"],
            ),
        }
    }

    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        check_cancel(&context.cancel)?;
        fields(&args, &["source"])?;
        let text = string(&args, "source", 4096)?;
        if text.is_empty() || text.chars().any(char::is_control) {
            return Err(failure(
                "Image source must be nonempty and contain no control characters.",
            ));
        }
        // Preparation only validates syntax. Neither name resolution nor any
        // source filesystem lookup is performed until the runner authorizes it.
        let invalid_url = || failure("Use a public HTTPS image URL without credentials.");
        let (source, effect) = if text
            .get(..8)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("https://"))
        {
            let url = public_url(&text).map_err(|_| invalid_url())?;
            let host = url.host_str().ok_or_else(invalid_url)?;
            (
                Source::Https(text.clone()),
                format!(
                    "Download an image over HTTPS. This contacts {host} and may follow redirects to other public hosts."
                ),
            )
        } else {
            if text.contains("://") || reqwest::Url::parse(&text).is_ok() {
                return Err(invalid_url());
            }
            if !self.workspace_tools {
                return Err(failure(
                    "Local image imports require workspace tools to be enabled.",
                ));
            }
            let path = PathBuf::from(&text);
            if text.contains('\\')
                || text.ends_with('/')
                || text.ends_with("/.")
                || path.file_name().is_none()
                || path.components().any(|part| part == Component::ParentDir)
            {
                return Err(failure("Use a file path without '..' or backslashes."));
            }
            (
                Source::Local {
                    path,
                    workspace: context.workspace,
                },
                "Read and copy this image file on the backend host (relative paths are resolved in the session workspace).".to_owned(),
            )
        };
        let approval = format!(
            "{effect} The imported copy will be stored in this conversation and may sync to connected clients.\n\nSource:\n{text}"
        );
        Ok(Box::new(Import {
            images: self.images.clone(),
            fetcher: self.fetcher.clone(),
            source,
            approval,
            resource: ResourceRef {
                id: new_id(),
                call_id: context.call_id,
                kind: ResourceKind::Image,
            },
            cancel: context.cancel,
        }))
    }
}

#[async_trait]
impl PreparedTool for Import {
    fn approval(&self) -> Option<&str> {
        Some(&self.approval)
    }

    fn resources(&self) -> Vec<ResourceRef> {
        vec![self.resource.clone()]
    }

    async fn execute(self: Box<Self>) -> Result<String> {
        Ok(self.execute_output().await?.text)
    }

    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        check_cancel(&self.cancel)?;
        let bytes = match self.source {
            Source::Local { path, workspace } => {
                let cancel = self.cancel.clone();
                blocking(move || read_local(&path, Path::new(&workspace), &cancel))
                    .await
                    .map_err(|error| match error {
                        Error::Internal => {
                            failure("Could not read the image file without following symlinks.")
                        }
                        error => error,
                    })?
            }
            Source::Https(url) => self.fetcher.fetch_image(&url, &self.cancel).await?,
        };
        let validate = self
            .images
            .prepare(self.resource.id, "Imported image".into(), bytes);
        let prepared = tokio::select! { biased;
            _ = self.cancel.cancelled() => return Err(Error::Cancelled),
            result = validate => result.map_err(|error| match error {
                Error::Invalid(_) => failure("Image data must be a valid non-animated PNG or JPEG within the image limits."),
                error => error,
            })?,
        };
        check_cancel(&self.cancel)?;
        // Once publication starts, await it so the runner can account for its effects.
        let image = self.images.put_prepared(prepared).await?;
        let text = format!(
            "Imported image asset {} ({}×{}, {}). This immutable copy is stored in the conversation and may sync to connected clients. The image bytes were not sent to the chat model; do not claim to have inspected them.\n\n{}\n\n{MARKDOWN_IMAGE_GUIDANCE}",
            image.id,
            image.width,
            image.height,
            image.media_type,
            image_markdown(&image)
        );
        Ok(ToolOutput {
            text,
            details: Some(ToolDetails::Image {
                image,
                origin: IMPORTED_IMAGE_ORIGIN.into(),
            }),
        })
    }
}

// Recognize fixed OS aliases without canonicalizing any caller-controlled
// component. In particular, workspace and temp subdirectories may not be symlinks.
fn backend_path(path: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    for alias in ["/tmp", "/var", "/etc"] {
        let canonical = Path::new("/private").join(&alias[1..]);
        if let Ok(suffix) = path.strip_prefix(alias)
            && std::fs::canonicalize(alias)
                .as_ref()
                .is_ok_and(|actual| actual == &canonical)
        {
            return canonical.join(suffix);
        }
    }
    path.to_owned()
}

fn absolute_root(path: &Path) -> bool {
    path.is_absolute() && !path.components().any(|part| part == Component::ParentDir)
}

fn read_local(path: &Path, workspace: &Path, cancel: &CancellationToken) -> Result<Vec<u8>> {
    check_cancel(cancel)?;
    let absolute = if path.is_absolute() {
        let target = backend_path(path);
        let temp = std::env::temp_dir();
        let allowed = [workspace, &temp, Path::new("/tmp")]
            .into_iter()
            .any(|root| {
                absolute_root(root)
                    && target
                        .strip_prefix(backend_path(root))
                        .is_ok_and(|suffix| suffix.file_name().is_some())
            });
        if !allowed {
            return Err(failure(
                "Absolute image paths must be inside the workspace or backend temp directory.",
            ));
        }
        target
    } else if absolute_root(workspace) {
        backend_path(workspace).join(path)
    } else {
        return Err(failure(
            "Image import requires an absolute workspace directory.",
        ));
    };

    // Walk using directory descriptors from /, not by re-opening a path that
    // was previously checked. No intermediate or final symlink is followed.
    let mut directory = File::open("/")?;
    let mut components = absolute.components().skip(1).peekable();
    while let Some(part) = components.next() {
        check_cancel(cancel)?;
        let Component::Normal(name) = part else {
            return Err(failure("Invalid image path."));
        };
        let name = CString::new(name.as_bytes()).map_err(|_| failure("Invalid image path."))?;
        if components.peek().is_none() {
            return read_regular(&directory, &name, cancel);
        }
        directory = open_at(&directory, &name, libc::O_DIRECTORY)?;
    }
    Err(failure("Image source must be a regular file."))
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
    let invalid = || failure("Image source must be a regular file of at most 8 MiB.");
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
    let changed = || failure("Image file changed during reading.");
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
