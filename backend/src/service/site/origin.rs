//! A site gets its own loopback port. This listener never handles an agent
//! request, sees an API token from the viewer, or grants cross-origin access.
use super::{LocalSite, file_status};
use axum::{
    body::Body,
    http::{Method, Request, Response, StatusCode, header},
};
use hyper::body::Incoming;
use std::{convert::Infallible, io, net::Ipv4Addr, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncSeekExt},
    net::TcpListener,
    task::JoinSet,
};
use tokio_util::io::ReaderStream;

// Only the private inspector requests this small sample. Do not retain URL
// queries, referrers, headers or failed requests on a normal display origin.
#[derive(Default, Clone)]
pub(crate) struct FailedLoads(Arc<std::sync::Mutex<Vec<(String, u16)>>>);
impl FailedLoads {
    pub(crate) fn take(&self) -> Vec<(String, u16)> {
        std::mem::take(&mut self.0.lock().unwrap())
    }
}

pub(crate) struct Origin {
    listener: TcpListener,
    authority: String,
    site: LocalSite,
    failures: Option<FailedLoads>,
}

impl Origin {
    pub(crate) async fn bind(site: LocalSite) -> io::Result<Self> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
        let authority = listener.local_addr()?.to_string();
        Ok(Self {
            listener,
            authority,
            site,
            failures: None,
        })
    }

    pub(crate) fn observe_failures(&mut self) -> FailedLoads {
        self.failures.get_or_insert_default().clone()
    }

    pub(crate) fn url(&self) -> String {
        format!("http://{}{}", self.authority, self.site.pathname())
    }

    // Dropping this future closes the listener and aborts all connections.
    // Queue excess requests in the listen backlog. Use one HTTP exchange per
    // connection so idle pools cannot hold all available read slots.
    pub(crate) async fn serve(self) {
        let mut connections = JoinSet::new();
        let site = Arc::new(self.site);
        loop {
            tokio::select! {
                Some(_) = connections.join_next(), if !connections.is_empty() => (),
                socket = self.listener.accept(), if connections.len() < 64 => {
                    let Ok((socket, peer)) = socket else { break };
                    if !peer.ip().is_loopback() { continue; }
                    let site = site.clone();
                    let authority = self.authority.clone();
                    let failures = self.failures.clone();
                    connections.spawn(async move {
                        let handler = hyper::service::service_fn(move |request| {
                            let site = site.clone();
                            let allowed = allowed(&request, &authority);
                            let observation = failures.clone().filter(|_| allowed).map(|events| {
                                (events, request.uri().path().chars().take(512).collect::<String>())
                            });
                            async move {
                                let result = if allowed { respond(site, request).await } else { Err(StatusCode::FORBIDDEN) };
                                let response = result.unwrap_or_else(|status| {
                                    headers().status(status).body(Body::empty()).unwrap()
                                });
                                if let Some((events, path)) = observation.filter(|_| !response.status().is_success()) {
                                    let mut events = events.0.lock().unwrap();
                                    if events.len() < 12 { events.push((path, response.status().as_u16())); }
                                }
                                Ok::<_, Infallible>(response)
                            }
                        });
                        let _ = hyper::server::conn::http1::Builder::new()
                            .keep_alive(false)
                            .timer(hyper_util::rt::TokioTimer::new())
                            .header_read_timeout(Duration::from_secs(15))
                            .serve_connection(hyper_util::rt::TokioIo::new(socket), handler).await;
                    });
                }
            }
        }
    }
}

// Reject rebinding, foreign navigations and cross-site embeds as well as CORS
// requests. Different loopback ports are same-site but NOT same-origin.
fn allowed(request: &Request<Incoming>, authority: &str) -> bool {
    let headers = request.headers();
    let mut hosts = headers.get_all(header::HOST).iter();
    let origin = format!("http://{authority}");
    request.uri().authority().is_none()
        && hosts.next().is_some_and(|host| host == authority)
        && hosts.next().is_none()
        && headers
            .get_all(header::ORIGIN)
            .iter()
            .all(|v| v == origin.as_str())
        && headers
            .get_all("sec-fetch-site")
            .iter()
            .all(|v| v == "same-origin" || v == "none")
        && headers.get_all(header::REFERER).iter().all(|v| {
            v.to_str()
                .ok()
                .and_then(|s| s.strip_prefix(&origin))
                .is_some_and(|tail| tail.starts_with('/'))
        })
}

fn headers() -> axum::http::response::Builder {
    Response::builder()
        .header(header::CACHE_CONTROL, "no-store")
        .header("Cross-Origin-Resource-Policy", "same-origin")
        .header("Content-Security-Policy", "frame-ancestors 'self'")
        .header("Referrer-Policy", "no-referrer")
        .header("X-Content-Type-Options", "nosniff")
}

async fn respond(
    site: Arc<LocalSite>,
    request: Request<Incoming>,
) -> Result<Response<Body>, StatusCode> {
    if !matches!(*request.method(), Method::GET | Method::HEAD) {
        return Err(StatusCode::METHOD_NOT_ALLOWED);
    }
    let path = request.uri().path().to_owned();
    let asset = tokio::task::spawn_blocking(move || site.open(Some(&path)))
        .await
        .map_err(|_| StatusCode::INTERNAL_SERVER_ERROR)?
        .map_err(file_status)?;
    let size = asset.size;
    let mut response = headers()
        .header(header::ACCEPT_RANGES, "bytes")
        .header(header::CONTENT_TYPE, asset.mime);
    let mut ranges = request.headers().get_all(header::RANGE).iter();
    let (offset, length) = if let Some(value) = ranges.next() {
        let Some((start, end)) = value
            .to_str()
            .ok()
            .and_then(|s| range(s, size))
            .filter(|_| ranges.next().is_none())
        else {
            return Ok(response
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(header::CONTENT_RANGE, format!("bytes */{size}"))
                .body(Body::empty())
                .unwrap());
        };
        response = response
            .status(StatusCode::PARTIAL_CONTENT)
            .header(header::CONTENT_RANGE, format!("bytes {start}-{end}/{size}"));
        (start, end - start + 1)
    } else {
        (0, size)
    };
    let body = if request.method() == Method::HEAD || length == 0 {
        Body::empty()
    } else {
        let mut file = tokio::fs::File::from_std(asset.file);
        if offset != 0 {
            file.seek(io::SeekFrom::Start(offset))
                .await
                .map_err(file_status)?;
        }
        Body::from_stream(ReaderStream::with_capacity(file.take(length), 64 * 1024))
    };
    Ok(response
        .header(header::CONTENT_LENGTH, length)
        .body(body)
        .unwrap())
}

// WebKit media probes, seeks and suffix reads all use a single inclusive range.
fn range(value: &str, size: u64) -> Option<(u64, u64)> {
    let (unit, bytes) = value.split_once('=')?;
    if !unit.eq_ignore_ascii_case("bytes") || size == 0 {
        return None;
    }
    let (from, to) = bytes.trim().split_once('-')?;
    let number = |s: &str| {
        s.bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| s.parse::<u64>().ok())
            .flatten()
    };
    let start = if from.is_empty() {
        size.saturating_sub(number(to)?)
    } else {
        number(from)?
    };
    let end = if from.is_empty() || to.is_empty() {
        size - 1
    } else {
        number(to)?.min(size - 1)
    };
    (start <= end).then_some((start, end))
}
