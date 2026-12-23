//! Paired-device / bearer reads. The request selects a destination from a
//! settled reply; it is not a general file or URL reader.
use super::{
    markdown_image::{ImageResponse, deliver, is_https},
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
    let output = if metadata_only {
        ImageResponse::Dimensions
    } else {
        ImageResponse::Full
    };
    deliver(host, cid, source, output, cancel, |conversation, source| {
        let reader = if source.starts_with("asset:") {
            None
        } else if is_https(source) {
            Some("fetch_content")
        } else {
            Some("read_file")
        };
        conversation
            .message_image_workspace(&message, reader, |markdown| references(markdown, source))
    })
    .await
}

/// Deliberately a subset, not a second general Markdown renderer: only whole
/// top-level paragraphs of space-separated inline images with plain labels.
/// Do not start looking again inside an unknown block (e.g. fences or HTML
/// comments can contain blank lines). Plain prose and ATX headings may precede
/// an image paragraph. Scan lines without copying the conversation history.
fn references(markdown: &str, source: &str) -> bool {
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
            // Match the exact path the clients send. Never interpret a percent-
            // encoded scheme as a URL or use a local name to authorize an asset.
            let path = decoded_path(dest)?;
            let path = path.strip_prefix("./").unwrap_or(&path);
            let parts = if dest.starts_with('/') {
                &path[1..]
            } else {
                path
            };
            !path.starts_with('~')
                && !path.contains([':', '?', '#', '\\'])
                && !path.chars().any(char::is_control)
                && !parts.split('/').any(|p| matches!(p, "" | "." | ".."))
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

// A Markdown destination is a URL path, not form data. Decode UTF-8 once;
// preserve literal '+' and reject malformed escapes rather than guessing.
fn decoded_path(dest: &str) -> Option<String> {
    let mut bytes = dest.bytes();
    let mut path = Vec::with_capacity(dest.len());
    while let Some(byte) = bytes.next() {
        path.push(if byte == b'%' {
            let mut hex = || char::from(bytes.next()?).to_digit(16);
            (16 * hex()? + hex()?) as u8
        } else {
            byte
        });
    }
    String::from_utf8(path).ok()
}

#[cfg(test)]
mod tests;
