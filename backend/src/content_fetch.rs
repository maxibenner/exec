//! Direct public page and image fetching, separate from provider transports and credentials.
use crate::{Error, Result, check_cancel, sse::ByteStream};
use async_trait::async_trait;
use futures_util::StreamExt;
use reqwest::Url;
use std::{
    fs,
    net::{IpAddr, SocketAddr, ToSocketAddrs},
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio::{io::AsyncWriteExt, sync::Semaphore};
use tokio_util::sync::CancellationToken;
const FETCH_DEADLINE: Duration = Duration::from_secs(30);
// Bound the optional parser input, never the download.
const PREVIEW_LIMIT: usize = 1024 * 1024;
const TEXT_LIMIT: usize = 24000;
fn invalid_url() -> Error {
    Error::Tool("Expected a public HTTPS URL without credentials on port 443.".into())
}
fn transport_error(error: reqwest::Error) -> Error {
    Error::Tool(format!("Download: {}", error.without_url()))
}

pub fn public_address(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let value = u32::from(ip);
            ![
                (0x00000000, 8),
                (0x0a000000, 8),
                (0x64400000, 10),
                (0x7f000000, 8),
                (0xa9fe0000, 16),
                (0xac100000, 12),
                (0xc0000000, 24),
                (0xc0000200, 24),
                (0xc0586300, 24),
                (0xc0a80000, 16),
                (0xc6120000, 15),
                (0xc6336400, 24),
                (0xcb007100, 24),
                (0xe0000000, 3),
            ]
            .iter()
            .any(|(network, bits)| value >> (32 - bits) == network >> (32 - bits))
        }
        IpAddr::V6(ip) => {
            let b = ip.octets();
            b[0] & 0xe0 == 0x20
                && !(b[0] == 0x20 && b[1] == 1 && (b[2] < 2 || (b[2] == 0x0d && b[3] == 0xb8)))
                && !(b[0] == 0x20 && b[1] == 2)
                && !(b[0] == 0x3f && b[1] == 0xff && b[2] & 0xf0 == 0)
        }
    }
}
pub fn public_url(text: &str) -> Result<Url> {
    if text.is_empty()
        || text.len() > 2048
        || text.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(invalid_url());
    }
    let mut url = Url::parse(text).map_err(|_| invalid_url())?;
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port_or_known_default() != Some(443)
    {
        return Err(invalid_url());
    }
    let host = url
        .host_str()
        .ok_or_else(invalid_url)?
        .trim_matches(['[', ']'])
        .trim_end_matches('.')
        .to_lowercase();
    if !host.contains(['.', ':'])
        || [
            "localhost",
            "local",
            "internal",
            "home",
            "lan",
            "test",
            "invalid",
            "onion",
            "home.arpa",
        ]
        .iter()
        .any(|suffix| host == *suffix || host.ends_with(&format!(".{suffix}")))
    {
        return Err(invalid_url());
    }
    if let Ok(ip) = host.parse::<IpAddr>()
        && !public_address(ip)
    {
        return Err(invalid_url());
    }
    url.set_fragment(None);
    Ok(url)
}
pub use crate::core::FetchedContent;
pub(crate) const SOURCE_IMAGE_LIMIT: usize = 64 * 1024 * 1024;
#[async_trait]
pub trait Resolver: Send + Sync {
    async fn resolve(&self, host: &str) -> Result<Vec<SocketAddr>>;
}
pub struct SystemResolver;
static SYSTEM_DNS_SLOTS: Semaphore = Semaphore::const_new(4);

async fn bounded_lookup(
    slots: &'static Semaphore,
    lookup: impl FnOnce() -> std::io::Result<Vec<SocketAddr>> + Send + 'static,
) -> Result<Vec<SocketAddr>> {
    // Queue instead of failing when all workers are busy. A lookup can outlive the
    // request, so the blocking worker (not its async caller) must own the slot.
    let slot = slots.acquire().await.map_err(|_| Error::Internal)?;
    tokio::task::spawn_blocking(move || {
        let _slot = slot;
        lookup().map_err(|e| Error::Tool(format!("DNS lookup: {e}")))
    })
    .await
    .map_err(|_| Error::Internal)?
}

#[async_trait]
impl Resolver for SystemResolver {
    async fn resolve(&self, host: &str) -> Result<Vec<SocketAddr>> {
        if let Ok(ip) = host.parse::<IpAddr>() {
            return Ok(vec![SocketAddr::new(ip, 443)]);
        }
        let host = host.to_owned();
        bounded_lookup(&SYSTEM_DNS_SLOTS, move || {
            (host.as_str(), 443)
                .to_socket_addrs()
                .map(Iterator::collect)
        })
        .await
    }
}
pub struct PageResponse {
    pub status: u16,
    pub content_type: String,
    pub location: Option<String>,
    pub body: ByteStream,
}
#[derive(Clone, Copy)]
pub enum FetchKind {
    Page,
    Image,
}
impl FetchKind {
    fn accept(self) -> &'static str {
        match self {
            Self::Page => "*/*",
            Self::Image => "image/png, image/jpeg",
        }
    }
}
#[async_trait]
pub trait PageTransport: Send + Sync {
    async fn get(
        &self,
        url: &Url,
        addresses: &[SocketAddr],
        cancel: CancellationToken,
    ) -> Result<PageResponse>;

    /// Transports can use the kind to negotiate content.
    async fn get_for(
        &self,
        url: &Url,
        addresses: &[SocketAddr],
        _kind: FetchKind,
        cancel: CancellationToken,
    ) -> Result<PageResponse> {
        self.get(url, addresses, cancel).await
    }
}
pub struct PublicPageTransport;
#[async_trait]
impl PageTransport for PublicPageTransport {
    async fn get(
        &self,
        url: &Url,
        addresses: &[SocketAddr],
        cancel: CancellationToken,
    ) -> Result<PageResponse> {
        self.get_for(url, addresses, FetchKind::Page, cancel).await
    }
    async fn get_for(
        &self,
        url: &Url,
        addresses: &[SocketAddr],
        kind: FetchKind,
        cancel: CancellationToken,
    ) -> Result<PageResponse> {
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .referer(false)
            .no_proxy()
            .pool_max_idle_per_host(0)
            .connect_timeout(FETCH_DEADLINE)
            .read_timeout(FETCH_DEADLINE)
            .resolve_to_addrs(url.host_str().ok_or_else(invalid_url)?, addresses)
            .build()
            .map_err(transport_error)?;
        let request = client
            .get(url.clone())
            .header("Accept", kind.accept())
            .header("User-Agent", "Exec/1.0");
        let response = tokio::select! { biased;
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            result = request.send() => result.map_err(transport_error)?,
        };
        if response
            .remote_addr()
            .is_none_or(|peer| !addresses.contains(&peer) || !public_address(peer.ip()))
        {
            return Err(Error::Tool(
                "Response peer was not a verified public address.".into(),
            ));
        }
        let header = |key| {
            response
                .headers()
                .get(key)
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned)
        };
        Ok(PageResponse {
            status: response.status().as_u16(),
            content_type: header("content-type").unwrap_or_default(),
            location: header("location"),
            body: Box::pin(
                response
                    .bytes_stream()
                    .map(|chunk| chunk.map_err(transport_error)),
            ),
        })
    }
}
pub(crate) struct Download {
    pub url: String,
    pub mime: String,
    pub bytes: u64,
    prefix: Vec<u8>,
}
impl Download {
    pub async fn extract(self) -> Result<FetchedContent> {
        let Self {
            url,
            mime,
            bytes,
            mut prefix,
        } = self;
        if !mime.starts_with("text/")
            && !matches!(
                mime.as_str(),
                "application/xml" | "application/json" | "application/xhtml+xml"
            )
        {
            return Err(Error::Tool(format!("No text extractor for {mime}.")));
        }
        tokio::task::spawn_blocking(move || {
            let partial = bytes > prefix.len() as u64;
            if partial
                && let Err(e) = std::str::from_utf8(&prefix)
                && e.error_len().is_none()
            {
                prefix.truncate(e.valid_up_to());
            }
            let (text, truncated) = extract_text(&prefix, &mime)?;
            Ok(FetchedContent {
                url,
                content_type: mime,
                text,
                truncated: partial || truncated,
            })
        })
        .await
        .map_err(|_| Error::Internal)?
    }
}

/// The target appears atomically only after the last byte. Dropping the
/// future on cancellation or a stream error also removes the partial file.
struct Partial(PathBuf);
impl Drop for Partial {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// For consumers such as media inspection. The destination must be new.
pub async fn download_to(url: &str, dest: &Path, cancel: &CancellationToken) -> Result<()> {
    ContentFetcher::default()
        .download(url, Some(dest), false, cancel)
        .await?;
    Ok(())
}

#[derive(Clone)]
pub struct ContentFetcher {
    resolver: Arc<dyn Resolver>,
    transport: Arc<dyn PageTransport>,
}
impl Default for ContentFetcher {
    fn default() -> Self {
        Self::new(Arc::new(SystemResolver), Arc::new(PublicPageTransport))
    }
}
impl ContentFetcher {
    pub fn new(resolver: Arc<dyn Resolver>, transport: Arc<dyn PageTransport>) -> Self {
        Self {
            resolver,
            transport,
        }
    }
    /// Text-only API callers have no session. They need only a bounded prefix.
    pub async fn fetch(&self, url: &str, cancel: CancellationToken) -> Result<FetchedContent> {
        let download = self.download(url, None, true, &cancel).await?;
        tokio::select! { biased;
            _=cancel.cancelled()=>Err(Error::Cancelled),
            result=download.extract()=>result,
        }
    }

    pub(crate) async fn download(
        &self,
        url: &str,
        dest: Option<&Path>,
        preview: bool,
        cancel: &CancellationToken,
    ) -> Result<Download> {
        let run = async {
            let (url, mime, mut body) = self.open(url, FetchKind::Page, cancel).await?;
            let mut download = Download {
                url: url.into(),
                mime,
                bytes: 0,
                prefix: Vec::new(),
            };
            let io_error = |path: &Path, error| {
                Error::Tool(format!("Save download {}: {error}", path.display()))
            };
            let mut output = if let Some(path) = dest {
                let part = path.with_file_name(format!(".download-{}", crate::core::new_id()));
                let file = fs::OpenOptions::new()
                    .create_new(true)
                    .write(true)
                    .mode(0o600)
                    .open(&part)
                    .map_err(|e| io_error(path, e))?;
                Some((
                    path,
                    Partial(part),
                    tokio::io::BufWriter::new(tokio::fs::File::from_std(file)),
                ))
            } else {
                None
            };
            while let Some(chunk) = body.next().await {
                check_cancel(cancel)?;
                let chunk = chunk?;
                download.bytes += chunk.len() as u64;
                if preview {
                    let n = (PREVIEW_LIMIT - download.prefix.len()).min(chunk.len());
                    download.prefix.extend_from_slice(&chunk[..n]);
                }
                if let Some((path, _, file)) = &mut output {
                    file.write_all(&chunk)
                        .await
                        .map_err(|e| io_error(path, e))?;
                } else if download.bytes > PREVIEW_LIMIT as u64 {
                    break;
                }
            }
            if let Some((path, part, mut file)) = output {
                file.flush().await.map_err(|e| io_error(path, e))?;
                check_cancel(cancel)?;
                fs::hard_link(&part.0, path).map_err(|e| io_error(path, e))?;
            }
            Ok(download)
        };
        tokio::select! { biased;
            _ = cancel.cancelled() => Err(Error::Cancelled),
            result = run => result,
        }
    }

    pub(crate) async fn fetch_image(
        &self,
        url: &str,
        cancel: &CancellationToken,
    ) -> Result<Vec<u8>> {
        let run = async {
            let (_, mime, mut body) = self.open(url, FetchKind::Image, cancel).await?;
            if !matches!(mime.as_str(), "image/png" | "image/jpeg") {
                return Err(Error::Tool("Expected PNG or JPEG.".into()));
            }
            let mut bytes = Vec::new();
            while let Some(chunk) = body.next().await {
                check_cancel(cancel)?;
                let chunk = chunk?;
                if chunk.len() > crate::core::MAX_IMAGE_BYTES - bytes.len() {
                    return Err(Error::Tool(
                        "Markdown image exceeds the decode limit.".into(),
                    ));
                }
                bytes.extend_from_slice(&chunk);
            }
            Ok(bytes)
        };
        tokio::select! { biased;
            _=cancel.cancelled()=>Err(Error::Cancelled),
            result=tokio::time::timeout(FETCH_DEADLINE,run)=>match result {
                Ok(Ok(bytes))=>Ok(bytes),
                Ok(Err(Error::Cancelled))=>Err(Error::Cancelled),
                _=>Err(Error::Tool("Image download failed or the public response was not a bounded PNG or JPEG.".into())),
            },
        }
    }
    async fn open(
        &self,
        text: &str,
        kind: FetchKind,
        cancel: &CancellationToken,
    ) -> Result<(Url, String, ByteStream)> {
        let mut url = public_url(text)?;
        for redirects in 0..=3 {
            check_cancel(cancel)?;
            let host = url
                .host_str()
                .ok_or_else(invalid_url)?
                .trim_matches(['[', ']']);
            let addresses = self.resolver.resolve(host).await?;
            if addresses.is_empty()
                || addresses
                    .iter()
                    .any(|a| a.port() != 443 || !public_address(a.ip()))
            {
                return Err(Error::Tool(
                    "DNS returned no addresses or a non-public address.".into(),
                ));
            }
            check_cancel(cancel)?;
            let response = self
                .transport
                .get_for(&url, &addresses, kind, cancel.clone())
                .await?;
            if [301, 302, 303, 307, 308].contains(&response.status) {
                if redirects == 3 {
                    return Err(Error::Tool("Too many HTTP redirects.".into()));
                }
                let mut target = url
                    .join(response.location.as_deref().ok_or_else(invalid_url)?)
                    .map_err(|_| invalid_url())?;
                if target.scheme() == "http" {
                    if target.port_or_known_default() != Some(80) {
                        return Err(invalid_url());
                    }
                    target.set_scheme("https").map_err(|_| invalid_url())?;
                    target.set_port(None).map_err(|_| invalid_url())?;
                }
                url = public_url(target.as_str())?;
                continue;
            }
            if !(200..300).contains(&response.status) {
                return Err(Error::Tool(format!(
                    "Download failed: HTTP {}.",
                    response.status
                )));
            }
            let mime = response
                .content_type
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            return Ok((url, mime, response.body));
        }
        Err(invalid_url())
    }
}
pub fn extract_text(bytes: &[u8], mime: &str) -> Result<(String, bool)> {
    let source =
        std::str::from_utf8(bytes).map_err(|_| Error::Tool("Text preview is not UTF-8.".into()))?;
    if source.contains('\0') {
        return Err(Error::Tool("Text preview contains NUL bytes.".into()));
    }
    let text = if ["text/html", "application/xhtml+xml"].contains(&mime) {
        let html = scraper::Html::parse_document(source);
        let mut text = String::new();
        for (index, node) in html.root_element().descendants().enumerate() {
            if index >= 400000 {
                return Err(Error::Tool("HTML preview is too complex.".into()));
            }
            if let scraper::node::Node::Text(value) = node.value() {
                let mut ancestors = node.ancestors();
                let mut hidden = false;
                for ancestor in ancestors.by_ref().take(256) {
                    if let scraper::node::Node::Element(element) = ancestor.value()
                        && ["script", "style", "noscript", "template", "svg", "head"]
                            .contains(&element.name())
                    {
                        hidden = true;
                        break;
                    }
                }
                if !hidden && ancestors.next().is_some() {
                    return Err(Error::Tool("HTML preview nesting is too deep.".into()));
                }
                if !hidden {
                    text.push_str(value);
                    text.push(' ');
                }
            }
        }
        text.split_whitespace().collect::<Vec<_>>().join(" ")
    } else {
        source.to_owned()
    };
    if text.trim().is_empty() {
        return Err(Error::Tool("No readable text in the preview.".into()));
    }
    let truncated = text.len() > TEXT_LIMIT;
    let mut text = text;
    let mut end = TEXT_LIMIT.min(text.len());
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text.truncate(end);
    Ok((text, truncated))
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::FutureExt;

    #[tokio::test]
    async fn cancelled_caller_does_not_release_a_running_dns_worker_slot() {
        static SLOT: Semaphore = Semaphore::const_new(1);
        let (started, running) = tokio::sync::oneshot::channel();
        let (release, stalled) = std::sync::mpsc::channel();
        let caller = tokio::spawn(bounded_lookup(&SLOT, move || {
            started.send(()).unwrap();
            stalled.recv().unwrap();
            Ok(vec![])
        }));
        running.await.unwrap();
        caller.abort();
        assert!(caller.await.unwrap_err().is_cancelled());
        assert!(
            bounded_lookup(&SLOT, || Ok(vec![]))
                .now_or_never()
                .is_none()
        );
        release.send(()).unwrap();
        let _slot = tokio::time::timeout(Duration::from_secs(3), SLOT.acquire())
            .await
            .unwrap()
            .unwrap();
    }
}
