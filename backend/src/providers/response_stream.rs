pub use crate::sse::ByteStream;
use crate::{Error, ProviderFailure, Result};
use futures_util::{StreamExt, stream::BoxStream};
fn invalid() -> Error {
    Error::Provider(ProviderFailure::Response)
}
/// Bounded framing only. No reconnection, inference retry, or EOF completion.
pub fn read_sse(bytes: ByteStream) -> BoxStream<'static, Result<String>> {
    read_sse_bounded(bytes, 256 * 1024, ProviderFailure::Response)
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
