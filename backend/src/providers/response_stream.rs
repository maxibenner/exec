pub use crate::sse::ByteStream;
use crate::{Error, ProviderFailure, Result};
use futures_util::{StreamExt, stream::BoxStream};
fn invalid() -> Error {
    Error::Provider(ProviderFailure::Response)
}
// One assembled JSON frame per call, independent of tool name, scope and
// escaping. Tool implementations validate their own decoded fields.
pub(super) const MAX_ARGUMENT_BYTES: usize = 4 * 1024 * 1024;
pub(super) fn tool_arguments(data: &str) -> Result<serde_json::Map<String, serde_json::Value>> {
    if data.len() > MAX_ARGUMENT_BYTES {
        return Err(invalid());
    }
    let value = serde_json::from_str(data).map_err(|_| invalid())?;
    if !crate::core::valid_json_depth(&value, 0) {
        return Err(invalid());
    }
    match value {
        serde_json::Value::Object(args) => Ok(args),
        _ => Err(invalid()),
    }
}

/// Bounded framing only. No reconnection, inference retry, or EOF completion.
/// Both adapters accept the same SSE envelope around an argument frame.
pub fn read_sse(bytes: ByteStream) -> BoxStream<'static, Result<String>> {
    read_sse_bounded(bytes, 5 * 1024 * 1024, ProviderFailure::MalformedResponse)
}
pub fn read_sse_bounded(
    bytes: ByteStream,
    event_limit: usize,
    utf8_failure: ProviderFailure,
) -> BoxStream<'static, Result<String>> {
    crate::sse::data_messages(
        bytes,
        crate::sse::Limits {
            chunk_bytes: 16 * 1024 * 1024,
            chunks: usize::MAX,
            line_bytes: event_limit,
            event_bytes: event_limit,
            total_bytes: 16 * 1024 * 1024,
        },
        invalid(),
        Error::Provider(utf8_failure),
    )
}
pub async fn read_json(mut bytes: ByteStream) -> Result<serde_json::Value> {
    let mut data = vec![];
    while let Some(chunk) = bytes.next().await {
        let chunk = chunk?;
        if data.len() + chunk.len() > 128 * 1024 {
            return Err(invalid());
        }
        data.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&data).map_err(|_| invalid())
}
