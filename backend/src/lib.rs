//! Provider-neutral agent runtime and private local service. No automatic retries.
#![cfg(unix)]
pub mod content_fetch;
pub mod core;
pub mod files;
pub mod images;
pub mod manager;
pub mod native;
pub mod providers;
mod remote;
pub mod server_config;
pub mod service;
mod service_auth;
mod sse;
pub mod storage;
pub mod tools;
mod workspace_instructions;
mod workspace_picker;

mod provider_diagnostics;
pub use provider_diagnostics::{
    ProviderDiagnostic, ProviderIoKind, ProviderNetworkDetail, ProviderProtocolFailure,
    ProviderResponseCode, ProviderResponseEvent, ProviderTransportKind, ProviderTransportPhase,
};

use std::fmt;
pub type Result<T> = std::result::Result<T, Error>;

/// Only explicitly safe diagnostics cross runtime and transport boundaries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    Cancelled,
    Busy,
    ProviderInUse,
    ConversationNotFound,
    Closed,
    WorkspaceLocked,
    Storage,
    Internal,
    Invalid(&'static str),
    Tool(String),
    Provider(ProviderFailure),
    ProviderDetailed {
        reason: ProviderFailure,
        detail: ProviderDiagnostic,
    },
    Api(u16),
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderFailure {
    Authentication,
    Quota,
    RateLimit,
    Request,
    Timeout,
    Transport,
    Response,
    EmptyResponse,
    IncompleteResponse,
    FailedResponse,
    StreamEnded,
    MalformedResponse,
    UnexpectedContentType,
    Unsupported,
}
impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let text = match self {
            Self::Cancelled => "Operation interrupted.",
            Self::Busy => {
                "Conversation is busy. Wait for execution or configuration changes to settle."
            }
            Self::ProviderInUse => {
                "Removing this provider requires confirmation to stop all sessions using it."
            }
            Self::ConversationNotFound => "Conversation not found.",
            Self::Closed => "Agent manager is closed.",
            Self::WorkspaceLocked => "Workspace cannot be changed after the first accepted turn.",
            Self::Storage => {
                "Could not save conversation. Work stopped; prior actions may have had effects. Reload the last durable checkpoint before continuing."
            }
            Self::Internal => "Operation failed. Inspect conversation state before continuing.",
            Self::Invalid(text) => text,
            Self::Tool(text) => text,
            Self::Api(status) => {
                return write!(
                    f,
                    "Service request failed (HTTP {status}). It may have taken effect. Inspect conversation state before continuing."
                );
            }
            Self::ProviderDetailed { reason, detail } => return detail.display(*reason, f),
            Self::Provider(code) => match code {
                ProviderFailure::Authentication => {
                    "Provider authentication failed. Check the configured credential."
                }
                ProviderFailure::Quota => "Provider balance or quota is insufficient.",
                ProviderFailure::RateLimit => "Provider rate limit reached.",
                ProviderFailure::Request => "Provider rejected the request.",
                ProviderFailure::Timeout => "Provider request timed out.",
                ProviderFailure::Transport => "Provider request failed.",
                ProviderFailure::Response => "Provider returned an invalid response.",
                ProviderFailure::EmptyResponse => "Provider returned no answer or tool calls.",
                ProviderFailure::IncompleteResponse => "Provider reported an incomplete response.",
                ProviderFailure::FailedResponse => "Provider reported a failed response.",
                ProviderFailure::StreamEnded => "Provider stream ended before completion.",
                ProviderFailure::MalformedResponse => "Could not decode the provider response.",
                ProviderFailure::UnexpectedContentType => {
                    "Unexpected provider response content type."
                }
                ProviderFailure::Unsupported => {
                    "The provider returned an unsupported response mode."
                }
            },
        };
        f.write_str(text)
    }
}
impl std::error::Error for Error {}
impl From<std::io::Error> for Error {
    fn from(_: std::io::Error) -> Self {
        Self::Internal
    }
}
impl From<serde_json::Error> for Error {
    fn from(_: serde_json::Error) -> Self {
        Self::Internal
    }
}
pub(crate) fn check_cancel(token: &tokio_util::sync::CancellationToken) -> Result<()> {
    if token.is_cancelled() {
        Err(Error::Cancelled)
    } else {
        Ok(())
    }
}
