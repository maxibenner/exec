//! Direct public page and image fetching, separate from provider transports and credentials.
use crate::{Error, Result, check_cancel, sse::ByteStream};
use async_trait::async_trait;
use futures_util::StreamExt;
use reqwest::Url;
use std::{
    net::{IpAddr, SocketAddr, ToSocketAddrs},
    sync::Arc,
    time::Duration,
};
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;
pub(crate) const FETCH_DEADLINE: Duration = Duration::from_secs(30);
const BODY_LIMIT: usize = 1024 * 1024;
const TEXT_LIMIT: usize = 24000;
fn failure() -> Error {
    Error::Tool("Content fetch failed or the public page was unsupported.".into())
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
        return Err(failure());
    }
    let mut url = Url::parse(text).map_err(|_| failure())?;
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port_or_known_default() != Some(443)
    {
        return Err(failure());
    }
    let host = url
        .host_str()
        .ok_or_else(failure)?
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
        return Err(failure());
    }
    if let Ok(ip) = host.parse::<IpAddr>()
        && !public_address(ip)
    {
        return Err(failure());
    }
    url.set_fragment(None);
    Ok(url)
}
pub use crate::core::FetchedContent;
use crate::core::IllustrationSourceKind;
pub(crate) const STREAM_BYTE_LIMIT: usize = 2 * 1024 * 1024;
pub(crate) const STREAM_DEADLINE: Duration = Duration::from_secs(300);
pub(crate) const SOURCE_TEXT_LIMIT: usize = 4 * 1024 * 1024;
pub(crate) const SOURCE_IMAGE_LIMIT: usize = 64 * 1024 * 1024;
pub(crate) const SOURCE_IMAGE_DEADLINE: Duration = Duration::from_secs(120);
pub(crate) const SOURCE_SCRIPT_LIMIT: usize = 4 * 1024 * 1024;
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
    // Fail before queueing work. Once started, the OS lookup can outlive the
    // request, so the blocking worker (not its async caller) must own the slot.
    let slot = slots.try_acquire().map_err(|_| failure())?;
    tokio::task::spawn_blocking(move || {
        let _slot = slot;
        lookup().map_err(|_| failure())
    })
    .await
    .map_err(|_| failure())?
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
    DeclaredText,
    DeclaredImage,
    DeclaredScript,
    DeclaredStream,
}
impl FetchKind {
    fn accept(self) -> &'static str {
        match self {
            Self::Page => "text/html, text/plain, text/markdown, application/json;q=0.8",
            Self::Image | Self::DeclaredImage => "image/png, image/jpeg",
            Self::DeclaredText => "application/json, text/csv, text/plain",
            Self::DeclaredStream => "text/event-stream",
            Self::DeclaredScript => "text/javascript, application/javascript",
        }
    }
    fn body_limit(self) -> usize {
        match self {
            Self::Page => BODY_LIMIT,
            Self::Image => crate::core::MAX_IMAGE_BYTES,
            Self::DeclaredText => SOURCE_TEXT_LIMIT,
            Self::DeclaredImage => SOURCE_IMAGE_LIMIT,
            Self::DeclaredScript => SOURCE_SCRIPT_LIMIT,
            Self::DeclaredStream => STREAM_BYTE_LIMIT,
        }
    }
    fn accepts(self, mime: &str) -> bool {
        match self {
            Self::Page => {
                mime.starts_with("text/")
                    || [
                        "application/json",
                        "application/xml",
                        "application/xhtml+xml",
                    ]
                    .contains(&mime)
            }
            Self::Image | Self::DeclaredImage => ["image/png", "image/jpeg"].contains(&mime),
            Self::DeclaredText => ["application/json", "text/csv", "text/plain"].contains(&mime),
            Self::DeclaredStream => mime == "text/event-stream",
            Self::DeclaredScript => matches!(mime, "text/javascript" | "application/javascript"),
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

    /// The caller also checks the response MIME and streamed size. Transports
    /// that negotiate content can use the kind to select request headers.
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
            .timeout(match kind {
                FetchKind::DeclaredStream => STREAM_DEADLINE,
                FetchKind::DeclaredImage => SOURCE_IMAGE_DEADLINE,
                _ => Duration::from_secs(20),
            })
            .resolve_to_addrs(url.host_str().ok_or_else(failure)?, addresses)
            .build()
            .map_err(|_| failure())?;
        let request = client
            .get(url.clone())
            .header("Accept", kind.accept())
            .header("User-Agent", "Exec/1.0");
        let response = tokio::select! { biased;
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            result = request.send() => result.map_err(|_| failure())?,
        };
        if response
            .remote_addr()
            .is_none_or(|peer| !addresses.contains(&peer) || !public_address(peer.ip()))
        {
            return Err(failure());
        }
        if response
            .content_length()
            .is_some_and(|size| size > kind.body_limit() as u64)
        {
            return Err(failure());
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
                    .map(|chunk| chunk.map_err(|_| failure())),
            ),
        })
    }
}
struct Download {
    url: Url,
    mime: String,
    bytes: Vec<u8>,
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
    pub async fn fetch(&self, url: &str, cancel: CancellationToken) -> Result<FetchedContent> {
        let run = self.fetch_inner(url, &cancel);
        tokio::select! { biased;
            _ = cancel.cancelled() => Err(Error::Cancelled),
            result = tokio::time::timeout(FETCH_DEADLINE, run) => result.map_err(|_| failure())?,
        }
    }
    async fn fetch_inner(&self, url: &str, cancel: &CancellationToken) -> Result<FetchedContent> {
        let Download { url, mime, bytes } = self.download(url, FetchKind::Page, cancel).await?;
        let parse_mime = mime.clone();
        let (text, truncated) =
            tokio::task::spawn_blocking(move || extract_text(&bytes, &parse_mime))
                .await
                .map_err(|_| failure())??;
        check_cancel(cancel)?;
        Ok(FetchedContent {
            url: url.into(),
            content_type: mime,
            text,
            truncated,
        })
    }
    pub(crate) async fn fetch_image(
        &self,
        url: &str,
        cancel: &CancellationToken,
    ) -> Result<Vec<u8>> {
        let unavailable = || {
            Error::Tool(
                "Image download failed or the public response was not a bounded PNG or JPEG."
                    .into(),
            )
        };
        let run = self.download(url, FetchKind::Image, cancel);
        tokio::select! { biased;
            _ = cancel.cancelled() => Err(Error::Cancelled),
            result = tokio::time::timeout(FETCH_DEADLINE, run) => {
                match result {
                    Ok(Ok(download)) => Ok(download.bytes),
                    Ok(Err(Error::Cancelled)) => Err(Error::Cancelled),
                    _ => Err(unavailable()),
                }
            },
        }
    }
    /// Only the declared resource: never follow redirects, even to the same origin.
    /// The broker owns cancellation and the deadline across both download and decode.
    pub(crate) async fn fetch_declared(
        &self,
        url: &str,
        kind: IllustrationSourceKind,
        cancel: &CancellationToken,
    ) -> Result<(String, Vec<u8>)> {
        let kind = match kind {
            IllustrationSourceKind::Stream => return Err(failure()),
            IllustrationSourceKind::Text => FetchKind::DeclaredText,
            IllustrationSourceKind::Image => FetchKind::DeclaredImage,
            IllustrationSourceKind::Script => FetchKind::DeclaredScript,
        };
        let download = self.download(url, kind, cancel).await?;
        Ok((download.mime, download.bytes))
    }
    async fn download(
        &self,
        text: &str,
        kind: FetchKind,
        cancel: &CancellationToken,
    ) -> Result<Download> {
        let (url, mime, mut body) = self.open(text, kind, cancel).await?;
        let mut bytes = Vec::new();
        while let Some(chunk) = body.next().await {
            check_cancel(cancel)?;
            let chunk = chunk?;
            if chunk.len() > kind.body_limit() - bytes.len() {
                return Err(failure());
            }
            bytes.extend_from_slice(&chunk);
        }
        check_cancel(cancel)?;
        Ok(Download { url, mime, bytes })
    }
    /// Return the verified response body without buffering or following redirects.
    pub(crate) async fn open_declared_stream(
        &self,
        url: &str,
        cancel: &CancellationToken,
    ) -> Result<ByteStream> {
        Ok(self.open(url, FetchKind::DeclaredStream, cancel).await?.2)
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
            let host = url.host_str().ok_or_else(failure)?.trim_matches(['[', ']']);
            let addresses = self.resolver.resolve(host).await?;
            if addresses.is_empty()
                || addresses.len() > 64
                || addresses
                    .iter()
                    .any(|a| a.port() != 443 || !public_address(a.ip()))
            {
                return Err(failure());
            }
            check_cancel(cancel)?;
            let response = self
                .transport
                .get_for(&url, &addresses, kind, cancel.clone())
                .await?;
            if [301, 302, 303, 307, 308].contains(&response.status) {
                if redirects == 3 || !matches!(kind, FetchKind::Page | FetchKind::Image) {
                    return Err(failure());
                }
                let mut target = url
                    .join(response.location.as_deref().ok_or_else(failure)?)
                    .map_err(|_| failure())?;
                if target.scheme() == "http" {
                    if target.port_or_known_default() != Some(80) {
                        return Err(failure());
                    }
                    target.set_scheme("https").map_err(|_| failure())?;
                    target.set_port(None).map_err(|_| failure())?;
                }
                url = public_url(target.as_str())?;
                continue;
            }
            if !(200..300).contains(&response.status)
                || (matches!(kind, FetchKind::DeclaredStream) && response.status != 200)
            {
                return Err(failure());
            }
            let mime = response
                .content_type
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            if !kind.accepts(&mime) {
                return Err(failure());
            }
            return Ok((url, mime, response.body));
        }
        Err(failure())
    }
}
pub fn extract_text(bytes: &[u8], mime: &str) -> Result<(String, bool)> {
    let source = std::str::from_utf8(bytes).map_err(|_| failure())?;
    if source.contains('\0') {
        return Err(failure());
    }
    let text = if ["text/html", "application/xhtml+xml"].contains(&mime) {
        let html = scraper::Html::parse_document(source);
        let mut text = String::new();
        for (index, node) in html.root_element().descendants().enumerate() {
            if index >= 400000 {
                return Err(failure());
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
                    return Err(failure());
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
        return Err(failure());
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
        assert!(matches!(
            bounded_lookup(&SLOT, || Ok(vec![])).now_or_never(),
            Some(Err(_))
        ));
        release.send(()).unwrap();
        let _slot = tokio::time::timeout(Duration::from_secs(3), SLOT.acquire())
            .await
            .unwrap()
            .unwrap();
    }
}
