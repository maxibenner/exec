//! Paired-device / bearer reads. The request selects a destination from a
//! settled reply; it is not a general file or URL reader.
use super::{
    markdown_image::{ImagePayload, ImageResponse, bounded_json, encode_with_permit, is_https},
    *,
};
pub(super) async fn read_response(
    host: &Host,
    cid: &str,
    request: Request<Body>,
    cancel: &CancellationToken,
    paired: bool,
) -> ApiResult<Response<Body>> {
    if !paired && !host.options.access.has_api_token() {
        return Err(ApiError::rejected(
            403,
            "Message images require authentication.",
        ));
    }
    identifier(cid)?;
    let reads = &host.markdown_images;
    let permit = reads
        .admit()
        .map_err(|_| ApiError::rejected(503, "Image read capacity is full."))?;
    #[derive(Deserialize)]
    #[serde(untagged, deny_unknown_fields)]
    enum Input {
        Fields {
            #[serde(rename = "messageID")]
            message: String,
            source: String,
            #[serde(rename = "metadataOnly")]
            metadata_only: bool,
        },
    }
    let Input::Fields {
        message,
        source,
        metadata_only,
    } = body_with_limit(request, cancel, 32 * 1024).await?;
    identifier(&message)?;
    text(&source, 4096)?;
    let missing = || ApiError::rejected(404, "Message image unavailable.");
    let asset = source.strip_prefix("asset:");
    let reader = asset.is_none().then_some(if is_https(&source) {
        "fetch_content"
    } else {
        "read_file"
    });
    let conversation = host.options.manager.get(cid)?;
    let workspace = conversation
        .message_image_workspace(&message, reader, |markdown| references(markdown, &source))
        .ok_or_else(missing)?;
    let (json, permit) = if let Some(id) = asset {
        identifier(id)?;
        let id = id.to_ascii_lowercase();
        if metadata_only {
            let image = conversation.downloadable_image(&id).ok_or_else(missing)?;
            return Ok(json_response(
                200,
                json!({"width":image.width,"height":image.height}),
            ));
        }
        let pixels = conversation
            .download_image(&id)
            .await?
            .ok_or_else(missing)?;
        encode_with_permit(permit, cancel, move |_| {
            Ok(serde_json::to_vec(&ImagePayload {
                data: pixels.base64,
                media_type: &pixels.image.media_type,
                width: pixels.image.width,
                height: pixels.image.height,
            })?)
        })
        .await?
    } else {
        let output = if metadata_only {
            ImageResponse::Dimensions
        } else {
            ImageResponse::Full
        };
        reads
            .load(source, workspace, cancel, permit, output)
            .await
            .map_err(|e| match e {
                Error::Tool(_) => ApiError::uncertain(502, "Image download failed."),
                Error::Cancelled => ApiError::uncertain(408, "Request interrupted."),
                other => other.into(),
            })?
    };
    Ok(bounded_json(json, permit))
}

/// Deliberately a subset, not a second general Markdown renderer: only whole
/// top-level paragraphs of space-separated inline images with plain labels.
/// Do not start looking again inside an unknown block (e.g. fences or HTML
/// comments can contain blank lines). Plain prose and ATX headings may precede
/// an image paragraph. Bound work while borrowing the conversation's history.
fn references(markdown: &str, source: &str) -> bool {
    if markdown.len() > 256 * 1024 {
        return false;
    }
    let mut image_only = true;
    let mut matched = false;
    for line in markdown.lines().chain(std::iter::once("")) {
        if line.trim_matches([' ', '\t']).is_empty() {
            if image_only && matched {
                return true;
            }
            image_only = true;
            matched = false;
            continue;
        }
        if line.contains(['\r', '<']) || line.contains("```") || line.contains("~~~") {
            return false;
        }
        if line.starts_with("![") {
            match image_line(line, source) {
                Some(found) => matched |= found,
                None => image_only = false,
            }
        } else if line.starts_with('#') || starts_with_prose(line) {
            image_only = false;
        } else {
            return false;
        }
    }
    false
}

// Recognize prose after a leading emphasis marker, not block markers like `* `.
fn starts_with_prose(line: &str) -> bool {
    line.starts_with(char::is_alphanumeric)
        || ["**", "__", "*", "_"].into_iter().any(|marker| {
            line.strip_prefix(marker).is_some_and(|text| {
                text.starts_with(char::is_alphanumeric) && text.contains(marker)
            })
        })
}

fn image_line(mut line: &str, source: &str) -> Option<bool> {
    let mut matched = false;
    loop {
        let (label, rest) = line.strip_prefix("![")?.split_once("](")?;
        if label.contains(['[', ']', '\\', '`', '*', '_']) {
            return None;
        }
        let (dest, tail) = rest.split_once(')')?;
        if dest.is_empty()
            || dest.len() > 4096
            || dest.chars().any(|c| c.is_whitespace() || c.is_control())
            || dest.contains(['(', '\\', '<', '>', '`', '[', ']', ';'])
        {
            return None;
        }
        matched |= if let Some(id) = dest.strip_prefix("asset:") {
            valid_id(id)
                && source
                    .strip_prefix("asset:")
                    .is_some_and(|s| id.eq_ignore_ascii_case(s))
        } else if is_https(dest) {
            source == dest
        } else {
            // Clients send a once-decoded workspace path. Support the standard
            // space escape only, and never reinterpret a local spelling as a URL.
            let path = dest.strip_prefix("./").unwrap_or(dest).replace("%20", " ");
            !path.starts_with('~')
                && !path.contains(['%', ':', '?', '#'])
                && !path.split('/').any(|p| matches!(p, "" | "." | ".."))
                && path == source
        };
        if tail.is_empty() {
            return Some(matched);
        }
        line = tail
            .strip_prefix([' ', '\t'])?
            .trim_start_matches([' ', '\t']);
        if line.is_empty() {
            return Some(matched);
        }
    }
}

#[cfg(test)]
mod tests;
