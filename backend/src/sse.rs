//! Bounded UTF-8 SSE data framing only. No reconnect, retry, or dispatch at EOF.
use crate::{Error, Result};
use bytes::Bytes;
use futures_util::{StreamExt, stream::BoxStream};

pub type ByteStream = BoxStream<'static, Result<Bytes>>;

pub(crate) struct Limits {
    pub chunk_bytes: usize,
    pub chunks: usize,
    pub line_bytes: usize,
    pub event_bytes: usize,
    pub total_bytes: usize,
}

pub(crate) fn data_messages(
    mut bytes: ByteStream,
    limits: Limits,
    invalid_frame: Error,
    invalid_utf8: Error,
) -> BoxStream<'static, Result<String>> {
    Box::pin(async_stream::try_stream! {
        let mut line = Vec::new();
        let mut data = String::new();
        let mut event_bytes = 0;
        let mut remaining = limits.total_bytes;
        let mut chunks = 0;
        let mut skip_lf = false;
        let mut first = true;
        while let Some(chunk) = bytes.next().await {
            let chunk = chunk?;
            if chunks == limits.chunks || chunk.len() > limits.chunk_bytes || chunk.len() > remaining {
                Err(invalid_frame.clone())?;
            }
            chunks += 1;
            remaining -= chunk.len();
            for byte in chunk {
                if skip_lf {
                    skip_lf = false;
                    if byte == b'\n' { continue; }
                }
                event_bytes += 1;
                if event_bytes > limits.event_bytes { Err(invalid_frame.clone())?; }
                if byte != b'\r' && byte != b'\n' {
                    if line.len() == limits.line_bytes { Err(invalid_frame.clone())?; }
                    line.push(byte);
                    continue;
                }
                skip_lf = byte == b'\r';
                let mut text = std::str::from_utf8(&line).map_err(|_| invalid_utf8.clone())?;
                if first {
                    first = false;
                    text = text.strip_prefix('\u{feff}').unwrap_or(text);
                }
                if text.is_empty() {
                    if data.pop().is_some() { // Strip the final data-line newline.
                        yield std::mem::take(&mut data);
                    }
                    event_bytes = 0;
                } else {
                    let (field, value) = text.split_once(':').unwrap_or((text, ""));
                    if field == "data" {
                        data.push_str(value.strip_prefix(' ').unwrap_or(value));
                        data.push('\n');
                    }
                }
                line.clear();
            }
        }
        std::str::from_utf8(&line).map_err(|_| invalid_utf8)?;
    })
}
