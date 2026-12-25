//! Authorize by completed result UUID, not a call id or client-provided path.
//! Desktop WebKit uses an independent HTTP listener. Paired clients terminate
//! HTTP on the device and transport bounded raw reads over the authenticated API.
mod files;
mod origin;
pub(crate) use files::LocalSite;
use files::file_status;
pub(crate) use origin::Origin;

use super::{ApiError, ApiResult, Host, LoopbackPeer, body_with_limit, identifier, json_response};
use crate::core::{Conversation, Message, MessageStatus, ToolDetails, ToolOutcome};
use axum::{
    body::Body,
    http::{Request, Response},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    io::{self, Read, Seek},
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio::sync::{Mutex, Semaphore};
use tokio_util::sync::CancellationToken;

fn missing() -> ApiError {
    ApiError::rejected(404, "Local site not found.")
}

fn local(host: &Host, request: &Request<Body>) -> bool {
    host.options.access.has_api_token() && request.extensions().get::<LoopbackPeer>().is_some()
}

fn expand(value: &str, session: &Path) -> Option<PathBuf> {
    if let Some(tail) = value.strip_prefix("$SESSION/") {
        return (session.is_absolute() && !tail.starts_with('/')).then(|| session.join(tail));
    }
    let path = Path::new(value);
    path.is_absolute().then(|| path.to_owned())
}

fn publication(conversation: &Conversation, id: &str) -> Option<LocalSite> {
    conversation.with_publications(|messages| {
        let mut found = messages
            .iter()
            .enumerate()
            .filter(|(_, message)| message.id().eq_ignore_ascii_case(id));
        let (
            index,
            Message::Tool {
                call_id,
                outcome: ToolOutcome::Completed,
                details:
                    Some(ToolDetails::Site {
                        path,
                        root: Some(root),
                        ..
                    }),
                ..
            },
        ) = found.next()?
        else {
            return None;
        };
        if found.next().is_some() {
            return None;
        }
        // Match within this assistant batch. Provider call IDs can repeat in later turns.
        let assistant = messages[..index]
            .iter()
            .rposition(|m| !matches!(m, Message::Tool { .. }))?;
        let Message::Assistant {
            calls,
            status: MessageStatus::Completed,
            ..
        } = &messages[assistant]
        else {
            return None;
        };
        let call = calls.get(index - assistant - 1)?;
        if call.name != "show_file"
            || call
                .arguments
                .get("mode")
                .is_some_and(|mode| mode != "show")
            || call.id != *call_id
        {
            return None;
        }
        let session = conversation.session_dir();
        LocalSite::new(expand(root, &session)?, expand(path, &session)?).ok()
    })
}

// One listener per (conversation, publication), even when multiple rows or
// windows open it. Its lifetime follows publication authority, not visibility.
#[derive(Clone, Default)]
pub(super) struct Origins(Arc<Mutex<HashMap<(String, String), String>>>);

pub(super) async fn open(
    host: &Host,
    id: &str,
    request: Request<Body>,
    cancel: &CancellationToken,
    remote: bool,
) -> ApiResult<Response<Body>> {
    if remote || !local(host, &request) {
        return Err(ApiError::rejected(
            403,
            "Sites require an authenticated local desktop connection.",
        ));
    }
    #[derive(Deserialize)]
    #[serde(untagged, deny_unknown_fields)]
    enum Input {
        Fields {
            #[serde(rename = "messageId")]
            message: String,
        },
    }
    let origins = request
        .extensions()
        .get::<Origins>()
        .cloned()
        .ok_or_else(missing)?;
    identifier(id)?;
    let Input::Fields { message } = body_with_limit(request, cancel, 4096).await?;
    identifier(&message)?;
    let key = (id.to_owned(), message.to_ascii_lowercase());
    let mut changes = host.subscribe_changes();
    let mut catalog = changes.borrow().catalog.clone();
    let mut revision = changes.borrow().conversations.get(id).cloned();
    let conversation = host.options.manager.get(id)?;
    let site = publication(&conversation, &message).ok_or_else(missing)?;
    let mut active = origins.0.lock().await;
    if let Some(url) = active.get(&key) {
        return Ok(json_response(200, serde_json::json!({"url":url})));
    }
    let origin = Origin::bind(site)
        .await
        .map_err(|_| ApiError::rejected(503, "Could not start the local site."))?;
    let url = origin.url();
    active.insert(key.clone(), url.clone());
    drop(active);
    let stop = host.stop.clone();
    host.handlers.spawn(async move {
        let revoked = async {
            while changes.changed().await.is_ok() {
                // Token deltas do not change publication authority. Never hold
                // a watch borrow while acquiring the conversation state lock.
                let changed = {
                    let current = changes.borrow_and_update();
                    if current.catalog == catalog {
                        continue;
                    }
                    catalog.clone_from(&current.catalog);
                    let next = current.conversations.get(&key.0);
                    if next == revision.as_ref() {
                        continue;
                    }
                    revision = next.cloned();
                    revision.is_some()
                };
                if !changed || publication(&conversation, &message).is_none() {
                    break;
                }
            }
        };
        tokio::select! { biased;
            _ = stop.cancelled() => (),
            _ = revoked => (),
            _ = origin.serve() => (),
        }
        origins.0.lock().await.remove(&key);
    });
    Ok(json_response(200, serde_json::json!({"url":url})))
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum ReadInput {
    Fields {
        #[serde(rename = "messageId")]
        message: String,
        #[serde(deserialize_with = "Option::deserialize")]
        path: Option<String>,
        offset: u64,
        length: u32,
    },
}

pub(super) async fn read(
    host: &Host,
    id: &str,
    request: Request<Body>,
    cancel: &CancellationToken,
    remote: bool,
) -> ApiResult<Response<Body>> {
    if !remote && !local(host, &request) {
        return Err(ApiError::rejected(
            403,
            "Site reads require an authenticated connection.",
        ));
    }
    identifier(id)?;
    let ReadInput::Fields {
        message,
        path,
        offset,
        length,
    } = body_with_limit(request, cancel, 32 * 1024).await?;
    identifier(&message)?;
    if length > 256 * 1024 {
        return Err(ApiError::rejected(400, "Read at most 256 KiB per request."));
    }
    static READS: Semaphore = Semaphore::const_new(32);
    let run = async {
        let permit = READS.acquire().await.unwrap();
        let conversation = host.options.manager.get(id)?;
        let site = publication(&conversation, &message).ok_or_else(missing)?;
        let packet = tokio::task::spawn_blocking(move || {
            let _permit = permit;
            chunk(&site, path.as_deref(), offset, length)
        })
        .await
        .map_err(|_| ApiError::rejected(500, "Site read failed."))??;
        Ok(Response::builder()
            .header("Content-Type", "application/octet-stream")
            .header("Cache-Control", "no-store")
            .body(Body::from(packet))
            .unwrap())
    };
    tokio::select! { biased;
        _ = cancel.cancelled() => Err(ApiError::rejected(408, "Site read interrupted.")),
        result = run => result,
    }
}

fn chunk(site: &LocalSite, path: Option<&str>, offset: u64, length: u32) -> ApiResult<Vec<u8>> {
    #[derive(Serialize)]
    struct Metadata {
        size: u64,
        mime: &'static str,
        path: String,
    }
    let failed =
        |error| ApiError::rejected(file_status(error).as_u16(), "Could not read the site file.");
    let mut asset = site.open(path).map_err(failed)?;
    let size = asset.size;
    if offset > size {
        return Err(ApiError::rejected(416, "Offset exceeds the file size."));
    }
    let mut packet = serde_json::to_vec(&Metadata {
        size,
        mime: asset.mime,
        path: asset.path,
    })
    .unwrap();
    packet.push(b'\n');
    let start = packet.len();
    let count = u64::from(length).min(size - offset) as usize;
    if count > 0 {
        packet.resize(start + count, 0);
        asset
            .file
            .seek(io::SeekFrom::Start(offset))
            .map_err(failed)?;
        asset
            .file
            .read_exact(&mut packet[start..])
            .map_err(failed)?;
    }
    Ok(packet)
}

#[cfg(test)]
mod tests;
