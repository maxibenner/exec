//! One upstream GET per viewing request. The worker owns the upstream body so
//! cancellation and policy checks don't depend on a slow client polling its body.
use super::super::{ApiError, ApiResult, Host};
use crate::{
    Error,
    content_fetch::{STREAM_BYTE_LIMIT, STREAM_DEADLINE},
    core::Conversation,
    sse::{ByteStream, Limits, data_messages},
};
use axum::{body::Body, http::Response};
use futures_util::StreamExt;
use std::{collections::VecDeque, sync::Arc, time::Duration};
use tokio::{
    sync::{OwnedSemaphorePermit, mpsc},
    time::{self, Instant},
};
use tokio_util::sync::CancellationToken;

const OPEN_TIMEOUT: Duration = Duration::from_secs(10);
const EVENT_TIMEOUT: Duration = Duration::from_secs(45);
const RECHECK: Duration = Duration::from_secs(1);
const EVENTS: usize = 1024;
const EVENTS_PER_SECOND: usize = 8;
const LIMITS: Limits = Limits {
    chunk_bytes: 64 * 1024,
    chunks: 16 * 1024,
    line_bytes: 8 * 1024,
    event_bytes: 16 * 1024,
    total_bytes: STREAM_BYTE_LIMIT,
};

async fn revoked(conversation: Arc<Conversation>) {
    loop {
        if !conversation.illustration_stream_allowed() {
            return;
        }
        time::sleep(RECHECK).await;
    }
}

pub(super) async fn response(
    host: &Host,
    conversation: Arc<Conversation>,
    url: &str,
    cancel: &CancellationToken,
    epoch: CancellationToken,
    permit: OwnedSemaphorePermit,
) -> ApiResult<Response<Body>> {
    let token = cancel.child_token();
    let guard = token.clone().drop_guard();
    let deadline = Instant::now() + STREAM_DEADLINE;
    let mut revoked = Box::pin({
        let epoch = epoch.clone();
        let conversation = conversation.clone();
        async move {
            tokio::select! { _ = epoch.cancelled() => (), _ = revoked(conversation) => () }
        }
    });
    let upstream = tokio::select! { biased;
        _ = token.cancelled() => return Err(ApiError::rejected(408, "Request interrupted.")),
        _ = &mut revoked => return Err(ApiError::rejected(404, "Illustration source unavailable.")),
        result = time::timeout(OPEN_TIMEOUT, host.markdown_images.fetcher.open_declared_stream(url, &token)) => result
            .map_err(|_| ApiError::uncertain(408, "Request timed out."))?
            .map_err(|_| ApiError::uncertain(502, "Illustration source unavailable."))?,
    };
    let (tx, mut rx) = mpsc::channel(1);
    let worker_token = token.clone();
    let worker_stop = host.stop.clone();
    let worker = host.handlers.spawn(async move {
        let _permit = permit;
        // Leave a little room before the hard request/reqwest deadline. A blocked
        // send still hits the hard cutoff; it cannot ask the viewer to renew.
        let lease_end = deadline - Duration::from_secs(1);
        tokio::select! { biased;
            _ = worker_token.cancelled() => None,
            _ = worker_stop.cancelled() => None,
            _ = &mut revoked => { worker_token.cancel(); None },
            _ = time::sleep_until(deadline) => { worker_token.cancel(); None },
            _ = tx.closed() => None,
            control = pump(upstream, &tx, lease_end) => control,
        }
    });
    let stop = host.stop.clone();
    let records = async_stream::stream! {
        let _guard = guard;
        let allowed = || !epoch.is_cancelled() && !token.is_cancelled() && !stop.is_cancelled() && conversation.illustration_stream_allowed();
        while let Some(record) = rx.recv().await {
            if !allowed() { return; }
            yield Ok::<_, std::io::Error>(record);
        }
        // Drain values in order. Never hold a slot or the upstream body waiting
        // for the viewer to read a terminal record or open its next request.
        if let Ok(Some(control)) = worker.await && allowed() {
            yield Ok(control.to_vec());
        }
    };
    Ok(Response::builder()
        .header("Content-Type", "application/x-ndjson")
        .header("Cache-Control", "no-store")
        .header("X-Content-Type-Options", "nosniff")
        .body(Body::from_stream(records))
        .unwrap())
}

async fn pump(
    upstream: ByteStream,
    tx: &mpsc::Sender<Vec<u8>>,
    lease_end: Instant,
) -> Option<&'static [u8]> {
    let invalid = Error::Invalid("Invalid illustration stream.");
    let mut data = data_messages(upstream, LIMITS, invalid.clone(), invalid);
    let mut recent = VecDeque::with_capacity(EVENTS_PER_SECOND);
    let mut idle = Instant::now() + EVENT_TIMEOUT;
    for _ in 0..EVENTS {
        // If both are ready, an idle timeout, upstream EOF or invalid record
        // wins over the lease timer. Never infer renewal from pump termination.
        let value = tokio::select! { biased;
            _ = time::sleep_until(idle) => return None,
            message = data.next() => match message {
                None => return Some(b"{\"control\":\"end\"}\n"),
                Some(result) => result.ok()?,
            },
            _ = time::sleep_until(lease_end) => return Some(b"{\"control\":\"renew\"}\n"),
        };
        let now = Instant::now();
        idle = now + EVENT_TIMEOUT;
        while recent
            .front()
            .is_some_and(|t| now - *t >= Duration::from_secs(1))
        {
            recent.pop_front();
        }
        if recent.len() == EVENTS_PER_SECOND {
            break;
        }
        recent.push_back(now);
        let mut line = serde_json::to_vec(&super::Payload { value }).expect("string serializes");
        line.push(b'\n');
        tx.send(line).await.ok()?;
    }
    None
}
