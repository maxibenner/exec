//! One filesystem boundary for WebKit, inspection, and the paired byte transport.
use axum::http::StatusCode;
use std::{
    ffi::CString,
    fmt::Write,
    fs::File,
    io,
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::ffi::OsStrExt,
    },
    path::{Component, Path, PathBuf},
};

#[derive(Clone, Debug)]
pub(crate) struct LocalSite {
    root: PathBuf,
    entry: PathBuf,
}

pub(super) struct Asset {
    pub file: File,
    pub size: u64,
    pub mime: &'static str,
    pub path: String,
}

impl LocalSite {
    pub(crate) fn new(root: PathBuf, path: PathBuf) -> io::Result<Self> {
        let entry = path.strip_prefix(&root).map_err(|_| invalid_path())?;
        if !root.is_absolute()
            || entry.as_os_str().is_empty()
            || path.to_str().is_none()
            || entry.as_os_str().as_bytes().contains(&b'\\')
            || path.components().any(|c| c == Component::ParentDir)
        {
            return Err(invalid_path());
        }
        Ok(Self {
            root,
            entry: entry.to_owned(),
        })
    }

    pub(crate) fn root(&self) -> &Path {
        &self.root
    }
    pub(crate) fn path(&self) -> PathBuf {
        self.root.join(&self.entry)
    }
    pub(super) fn pathname(&self) -> String {
        encode(&self.entry)
    }

    pub(crate) fn check_entry(&self) -> io::Result<()> {
        self.open(None).map(drop)
    }

    pub(super) fn open(&self, pathname: Option<&str>) -> io::Result<Asset> {
        let relative = match pathname {
            None => self.entry.clone(),
            Some(path) => decode(path)?,
        };
        let (file, size) = open_regular(&self.root.join(&relative))?;
        Ok(Asset {
            file,
            size,
            mime: mime(&relative),
            path: encode(&relative),
        })
    }
}

pub(super) fn file_status(error: io::Error) -> StatusCode {
    match error.kind() {
        io::ErrorKind::InvalidInput => StatusCode::BAD_REQUEST,
        io::ErrorKind::PermissionDenied => StatusCode::FORBIDDEN,
        io::ErrorKind::NotFound | io::ErrorKind::NotADirectory => StatusCode::NOT_FOUND,
        _ if error.raw_os_error() == Some(libc::ELOOP) => StatusCode::FORBIDDEN,
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    }
}

fn invalid_path() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "Expected a file inside the site root.",
    )
}

// A checked/canonicalized pathname can be swapped before open. Start at / on
// every read, including the root's ancestors, and never follow a link at any hop.
fn open_regular(path: &Path) -> io::Result<(File, u64)> {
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

fn encode(relative: &Path) -> String {
    let mut path = String::from("/");
    for &byte in relative.as_os_str().as_bytes() {
        if byte.is_ascii_alphanumeric() || b"/-_.~".contains(&byte) {
            path.push(char::from(byte));
        } else {
            write!(&mut path, "%{byte:02X}").unwrap();
        }
    }
    path
}

// URL paths, not form values. Decode each segment exactly once. Never let an
// encoded separator, dot segment, or a second leading slash reset the root.
fn decode(path: &str) -> io::Result<PathBuf> {
    let mut relative = PathBuf::new();
    let tail = path.strip_prefix('/').ok_or_else(invalid_path)?;
    let mut parts = tail.split('/').peekable();
    while let Some(part) = parts.next() {
        if part.is_empty() && parts.peek().is_none() {
            relative.push("index.html");
            break;
        }
        if part.is_empty() || part.contains(['?', '#', '\\']) {
            return Err(invalid_path());
        }
        let mut bytes = part.bytes();
        let mut decoded = Vec::with_capacity(part.len());
        while let Some(byte) = bytes.next() {
            let byte = if byte == b'%' {
                let mut digit = || {
                    bytes
                        .next()
                        .and_then(|b| char::from(b).to_digit(16))
                        .ok_or_else(invalid_path)
                };
                (digit()? * 16 + digit()?) as u8
            } else {
                byte
            };
            if matches!(byte, 0 | b'/' | b'\\') {
                return Err(invalid_path());
            }
            decoded.push(byte);
        }
        let name = String::from_utf8(decoded).map_err(|_| invalid_path())?;
        if matches!(name.as_str(), "." | "..") {
            return Err(invalid_path());
        }
        relative.push(name);
    }
    Ok(relative)
}

// Unknown extensions are still readable with fetch; don't sniff active content.
fn mime(path: &Path) -> &'static str {
    let extension = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    match extension.as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" | "cjs" => "text/javascript",
        "json" | "map" | "geojson" => "application/json",
        "webmanifest" => "application/manifest+json",
        "wasm" => "application/wasm",
        "xml" => "application/xml",
        "xhtml" => "application/xhtml+xml",
        "txt" | "log" => "text/plain; charset=utf-8",
        "md" => "text/markdown; charset=utf-8",
        "csv" => "text/csv; charset=utf-8",
        "pdf" => "application/pdf",
        "svg" => "image/svg+xml",
        "ico" => "image/x-icon",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "avif" => "image/avif",
        "webp" => "image/webp",
        "heic" => "image/heic",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "mp4" | "m4v" => "video/mp4",
        "mov" => "video/quicktime",
        "webm" => "video/webm",
        "ogv" => "video/ogg",
        "m3u8" => "application/vnd.apple.mpegurl",
        "ts" => "video/mp2t",
        "vtt" => "text/vtt",
        "mp3" => "audio/mpeg",
        "m4a" => "audio/mp4",
        "wav" => "audio/wav",
        "aac" => "audio/aac",
        "flac" => "audio/flac",
        "ogg" | "oga" | "opus" => "audio/ogg",
        _ => "application/octet-stream",
    }
}
