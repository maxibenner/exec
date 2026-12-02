use crate::provider_diagnostics::transport_error;
use crate::{Error, ProviderTransportPhase, Result};
use reqwest::{RequestBuilder, Response};
use std::time::Duration;
use tokio_util::sync::CancellationToken;

/// Callers use fixed origins with redirects and HTTP retries disabled. A connect
/// error means the connection never opened, so no request was dispatched. Never
/// replay a send error with an uncertain outcome or a response-body failure.
pub(super) async fn send(
    builder: RequestBuilder,
    retry_connect: bool,
    cancel: &CancellationToken,
) -> Result<Response> {
    let work = async {
        if retry_connect {
            for delay_ms in [250, 500] {
                let Some(attempt) = builder.try_clone() else {
                    break;
                };
                match attempt.send().await {
                    Err(error) if error.is_connect() => {
                        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                    }
                    result => return result,
                }
            }
        }
        builder.send().await
    };
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(Error::Cancelled),
        result = work => result.map_err(|e| transport_error(e, ProviderTransportPhase::Send)),
    }
}

#[cfg(test)]
mod tests;
