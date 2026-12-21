//! Read one input declared by a completed HTML publication. The request names a
//! result message and manifest key, never a URL, path, call ID, or tool arguments.
use super::{
    ApiError, ApiResult, Host, LoopbackPeer, body_with_limit, identifier,
    markdown_image::{bounded_json, encode_with_permit, read_local},
};
use crate::{
    Error, Result, check_cancel,
    content_fetch::{
        FETCH_DEADLINE, SOURCE_IMAGE_DEADLINE, SOURCE_IMAGE_LIMIT, SOURCE_SCRIPT_LIMIT,
        SOURCE_TEXT_LIMIT,
    },
    core::{
        IllustrationSource, IllustrationSourceKind, MAX_HTML_BYTES, Message, MessageStatus,
        ToolDetails, ToolOutcome, illustration_sources, valid_html_name,
    },
    images::validate_source_image,
};
use axum::{
    body::Body,
    http::{Request, Response},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use std::path::Path;
use tokio_util::sync::CancellationToken;

mod live;

#[derive(Serialize)]
struct Payload {
    value: String,
}

fn published_source(
    messages: &[Message],
    publication: &str,
    key: &str,
) -> Option<IllustrationSource> {
    // Records preserve UUID spelling. Require a unique match for this UUID only,
    // across all roles, before treating the selected message as a publication.
    let mut matches = messages
        .iter()
        .enumerate()
        .filter(|(_, m)| m.id().eq_ignore_ascii_case(publication));
    let (index, message) = matches.next()?;
    if matches.next().is_some() {
        return None;
    }
    let Message::Tool {
        call_id,
        text,
        outcome: ToolOutcome::Completed,
        details:
            Some(ToolDetails::Html {
                version: 1,
                name,
                revision,
                source,
            }),
        ..
    } = message
    else {
        return None;
    };
    // Results follow their assistant batch in call order. Never search by a
    // provider-supplied call ID across batches (including later history).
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
    let arg = |k| call.arguments.get(k).and_then(serde_json::Value::as_str);
    if call.id != *call_id
        || call.name != "show_file"
        || !valid_html_name(name)
        || arg("path") != Some(name)
        || arg("revision") != Some(revision)
        || arg("summary") != Some(text)
        || source.len() > MAX_HTML_BYTES
        || source.trim().is_empty()
        || source.contains('\0')
        || crate::tools::revision(source.as_bytes()) != *revision
    {
        return None;
    }
    illustration_sources(call)
        .ok()?
        .into_iter()
        .find(|s| s.name == key)
}

fn unavailable() -> Error {
    Error::Invalid("Illustration source unavailable.")
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum ReadMode {
    Source,
    Stream,
    Image,
}

impl ReadMode {
    fn accepts(self, kind: IllustrationSourceKind) -> bool {
        match self {
            Self::Source => kind != IllustrationSourceKind::Stream,
            Self::Stream => kind == IllustrationSourceKind::Stream,
            Self::Image => kind == IllustrationSourceKind::Image,
        }
    }
}

pub(super) async fn read_response(
    host: &Host,
    id: &str,
    request: Request<Body>,
    cancel: &CancellationToken,
    mode: ReadMode,
    paired: bool,
) -> ApiResult<Response<Body>> {
    let authorized = if paired {
        mode == ReadMode::Image
    } else {
        request.extensions().get::<LoopbackPeer>().is_some() && host.options.access.has_api_token()
    };
    if !authorized {
        return Err(ApiError::rejected(
            403,
            "Illustration sources require an authenticated local desktop connection.",
        ));
    }
    identifier(id)?;
    let reads = &host.markdown_images;
    let permit = if mode == ReadMode::Stream {
        reads
            .stream_slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| Error::Busy)
    } else {
        reads.admit()
    }
    .map_err(|_| ApiError::rejected(503, "Read capacity is full."))?;
    // A named-fields struct alone also accepts positional arrays in serde_json.
    #[derive(Deserialize)]
    #[serde(untagged, deny_unknown_fields)]
    enum Input {
        Fields {
            #[serde(rename = "publicationID")]
            publication: String,
            name: String,
        },
    }
    let Input::Fields { publication, name } = body_with_limit(request, cancel, 4096).await?;
    identifier(&publication)?;
    let missing = || ApiError::rejected(404, "Illustration source unavailable.");
    let conversation = host.options.manager.get(id)?;
    let (source, workspace, epoch) = conversation
        .authorize_illustration_read(|messages| {
            published_source(messages, &publication, &name).filter(|s| mode.accepts(s.kind))
        })
        .ok_or_else(missing)?;
    if mode == ReadMode::Stream {
        return live::response(host, conversation, &source.source, cancel, epoch, permit).await;
    }

    let token = cancel.child_token();
    let _stop_worker = token.clone().drop_guard();
    let deadline = if source.kind == IllustrationSourceKind::Image {
        SOURCE_IMAGE_DEADLINE
    } else {
        FETCH_DEADLINE
    };
    let run = async {
        check_cancel(&token)?;
        if let Some(id) = source.source.strip_prefix("asset:") {
            let pixels = conversation
                .download_image(id)
                .await?
                .ok_or_else(unavailable)?;
            return encode_with_permit(permit, &token, move |worker| {
                check_cancel(&worker)?;
                let value = format!("data:{};base64,{}", pixels.image.media_type, pixels.base64);
                Ok(serde_json::to_vec(&Payload { value })?)
            })
            .await;
        }
        let kind = source.kind;
        let downloaded = if source.source.starts_with("https://") {
            Some(
                reads
                    .fetcher
                    .fetch_declared(&source.source, kind, &token)
                    .await?,
            )
        } else {
            if !reads.workspace_tools {
                return Err(unavailable());
            }
            None
        };
        encode_with_permit(permit, &token, move |worker| {
            let (mime, bytes) = match downloaded {
                Some(data) => data,
                None => {
                    let path = Path::new(&source.source);
                    let (mime, limit) = local_type(path, kind).ok_or_else(unavailable)?;
                    let bytes = read_local(path, Path::new(&workspace), limit, &worker)?;
                    (mime.to_owned(), bytes)
                }
            };
            check_cancel(&worker)?;
            let json = source_json(&source, &mime, bytes)?;
            check_cancel(&worker)?;
            Ok(json)
        })
        .await
    };
    let (json, permit) = tokio::select! { biased;
        _ = token.cancelled() => Err(Error::Cancelled),
        result = tokio::time::timeout(deadline, run) => {
            result.map_err(|_| ApiError::uncertain(408, "Request timed out."))?
        }
    }
    .map_err(|e| match e {
        Error::Cancelled => ApiError::uncertain(408, "Request interrupted."),
        Error::Tool(_) => ApiError::uncertain(502, "Illustration source unavailable."),
        _ => ApiError::uncertain(400, "Illustration source unavailable."),
    })?;
    Ok(bounded_json(json, permit))
}

// Network types are allowlisted from the response Content-Type; workspace files
// use the separate suffix allowlist below. Both paths verify the same raw bytes.
fn source_json(source: &IllustrationSource, mime: &str, bytes: Vec<u8>) -> Result<Vec<u8>> {
    let value = match source.kind {
        IllustrationSourceKind::Stream => return Err(unavailable()),
        IllustrationSourceKind::Script => {
            if source
                .sha256
                .as_ref()
                .is_some_and(|pin| *pin != crate::tools::revision(&bytes))
            {
                return Err(unavailable());
            }
            let script = String::from_utf8(bytes).map_err(|_| unavailable())?;
            if script.contains('\0') || script.trim_start_matches('\u{feff}').trim().is_empty() {
                return Err(unavailable());
            }
            script
        }
        IllustrationSourceKind::Text => {
            let text = String::from_utf8(bytes).map_err(|_| unavailable())?;
            if text
                .chars()
                .any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n'))
            {
                return Err(unavailable());
            }
            if mime == "application/json" {
                serde_json::from_str::<serde_json::Value>(&text).map_err(|_| unavailable())?;
            }
            text
        }
        IllustrationSourceKind::Image => {
            let (media, _, _) = validate_source_image(&bytes)?;
            if mime != media {
                return Err(unavailable());
            }
            // The verified MIME and standard base64 alphabet need no JSON escaping.
            // Write directly to the response allocation, not via a second data URL.
            let prefix = format!(r#"{{"value":"data:{media};base64,"#);
            let mut json = String::with_capacity(prefix.len() + bytes.len().div_ceil(3) * 4 + 2);
            json.push_str(&prefix);
            STANDARD.encode_string(bytes, &mut json);
            json.push_str(r#""}"#);
            return Ok(json.into_bytes());
        }
    };
    Ok(serde_json::to_vec(&Payload { value })?)
}

fn local_type(path: &Path, kind: IllustrationSourceKind) -> Option<(&'static str, usize)> {
    let extension = path.extension()?.to_str()?.to_ascii_lowercase();
    Some(match (kind, extension.as_str()) {
        (IllustrationSourceKind::Script, "js") => ("text/javascript", SOURCE_SCRIPT_LIMIT),
        (IllustrationSourceKind::Text, "txt") => ("text/plain", SOURCE_TEXT_LIMIT),
        (IllustrationSourceKind::Text, "csv") => ("text/csv", SOURCE_TEXT_LIMIT),
        (IllustrationSourceKind::Text, "json") => ("application/json", SOURCE_TEXT_LIMIT),
        (IllustrationSourceKind::Image, "png") => ("image/png", SOURCE_IMAGE_LIMIT),
        (IllustrationSourceKind::Image, "jpg" | "jpeg") => ("image/jpeg", SOURCE_IMAGE_LIMIT),
        _ => return None,
    })
}

#[cfg(test)]
mod tests;
