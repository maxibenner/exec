//! Allowlisted provider failure details. Never retain reqwest errors, raw
//! responses, credentials or account information.
use crate::{Error, ProviderFailure};
use serde::{Deserialize, Serialize};
use std::{error::Error as _, fmt, io};
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum ProviderDiagnostic {
    Rejection(Box<ProviderRejection>),
    HttpStatus {
        status: u16,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        client_request_id: Option<Uuid>,
    },
    Transport {
        phase: ProviderTransportPhase,
        cause: ProviderTransportKind,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        network: Option<ProviderNetworkDetail>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        client_request_id: Option<Uuid>,
    },
    ResponseEvent {
        event: ProviderResponseEvent,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        code: Option<ProviderResponseCode>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        status: Option<u16>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        client_request_id: Option<Uuid>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderResponseEvent {
    #[serde(rename = "response.failed")]
    Failed,
    #[serde(rename = "response.incomplete")]
    Incomplete,
    #[serde(rename = "response.completed")]
    Completed,
    #[serde(rename = "response.done")]
    Done,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderResponseCode {
    ServerError,
    InternalServerError,
    RateLimitExceeded,
    InsufficientQuota,
    InvalidPrompt,
    InvalidRequestError,
    ContextLengthExceeded,
    ModelNotFound,
    VectorStoreTimeout,
    MaxOutputTokens,
    ContentFilter,
    Unrecognized,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderTransportPhase {
    Setup,
    Send,
    Body,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderTransportKind {
    Timeout,
    Connect,
    Request,
    Body,
    Decode,
    Other,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProviderNetworkDetail {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol: Option<ProviderProtocolFailure>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub io_kind: Option<ProviderIoKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os_error: Option<i32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderProtocolFailure {
    IncompleteMessage,
    Parse,
    Cancelled,
    Closed,
    BodyWriteAborted,
    Shutdown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProviderIoKind {
    ConnectionRefused,
    ConnectionReset,
    ConnectionAborted,
    NotConnected,
    HostUnreachable,
    NetworkUnreachable,
    NetworkDown,
    BrokenPipe,
    TimedOut,
    UnexpectedEof,
    InvalidData,
    PermissionDenied,
    Other,
}

/// Only constructed from individually checked error fields. Keep this boxed:
/// `Error` is also the error type for every non-provider operation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProviderRejection {
    pub(crate) status: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) event: Option<ProviderResponseEvent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) message: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) param: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) request_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) client_request_id: Option<Uuid>,
}

impl ProviderDiagnostic {
    pub(crate) fn display(
        &self,
        reason: ProviderFailure,
        f: &mut fmt::Formatter<'_>,
    ) -> fmt::Result {
        let fallback = Error::Provider(reason);
        match self {
            Self::Rejection(detail) => {
                match &detail.message {
                    Some(message) => f.write_str(message)?,
                    None => write!(f, "{fallback}")?,
                }
                write!(f, " (HTTP {}", detail.status)?;
                if let Some(code) = &detail.code {
                    write!(f, "; code: {code}")?;
                }
                if let Some(param) = &detail.param {
                    write!(f, "; param: {param}")?;
                }
                if let Some(id) = &detail.request_id {
                    write!(f, "; request ID: {id}")?;
                }
                f.write_str(")")
            }
            Self::HttpStatus { status, .. } => write!(f, "{fallback} (HTTP {status})"),
            Self::Transport {
                phase,
                cause,
                status,
                ..
            } => {
                let phase = match phase {
                    ProviderTransportPhase::Setup => "setting up the connection",
                    ProviderTransportPhase::Send => "sending the request",
                    ProviderTransportPhase::Body => "reading the response",
                };
                let failure = match cause {
                    ProviderTransportKind::Timeout => "Timed out",
                    ProviderTransportKind::Connect => "Could not connect to the provider",
                    ProviderTransportKind::Decode => "Could not decode provider data",
                    _ => "Provider connection failed",
                };
                write!(f, "{failure} while {phase}.")?;
                if let Some(status) = status {
                    write!(f, " (HTTP {status})")?;
                }
                Ok(())
            }
            Self::ResponseEvent { code, status, .. } => {
                write!(f, "{fallback}")?;
                if let Some(status) = status {
                    write!(f, " (HTTP {status})")?;
                }
                if let Some(code) = code {
                    write!(f, " (code: {code:?})")?;
                }
                Ok(())
            }
        }
    }
}

impl From<io::ErrorKind> for ProviderIoKind {
    fn from(kind: io::ErrorKind) -> Self {
        use io::ErrorKind as K;
        match kind {
            K::ConnectionRefused => Self::ConnectionRefused,
            K::ConnectionReset => Self::ConnectionReset,
            K::ConnectionAborted => Self::ConnectionAborted,
            K::NotConnected => Self::NotConnected,
            K::HostUnreachable => Self::HostUnreachable,
            K::NetworkUnreachable => Self::NetworkUnreachable,
            K::NetworkDown => Self::NetworkDown,
            K::BrokenPipe => Self::BrokenPipe,
            K::TimedOut => Self::TimedOut,
            K::UnexpectedEof => Self::UnexpectedEof,
            K::InvalidData => Self::InvalidData,
            K::PermissionDenied => Self::PermissionDenied,
            _ => Self::Other,
        }
    }
}

fn network_detail(error: &reqwest::Error) -> Option<ProviderNetworkDetail> {
    use ProviderProtocolFailure as P;
    let mut detail = ProviderNetworkDetail::default();
    let mut source = error.source();
    // Only inspect types, never Display or Debug. io::Error can hide a wrapped
    // error from source(), so look at get_ref() before following the chain.
    for _ in 0..16 {
        let Some(error) = source else { break };
        if let Some(io) = error.downcast_ref::<io::Error>() {
            if let Some(errno) = io.raw_os_error().filter(|_| detail.os_error.is_none()) {
                detail.os_error = Some(errno);
                detail.io_kind = Some(io.kind().into());
            } else {
                detail.io_kind.get_or_insert_with(|| io.kind().into());
            }
            source = io
                .get_ref()
                .map(|inner| inner as &dyn std::error::Error)
                .or_else(|| io.source());
            continue;
        }
        if let Some(hyper) = error.downcast_ref::<hyper::Error>() {
            detail.protocol = detail.protocol.or_else(|| {
                [
                    (hyper.is_incomplete_message(), P::IncompleteMessage),
                    (hyper.is_parse(), P::Parse),
                    (hyper.is_canceled(), P::Cancelled),
                    (hyper.is_closed(), P::Closed),
                    (hyper.is_body_write_aborted(), P::BodyWriteAborted),
                    (hyper.is_shutdown(), P::Shutdown),
                ]
                .into_iter()
                .find_map(|(matches, kind)| matches.then_some(kind))
            });
        }
        source = error.source();
    }
    (detail != ProviderNetworkDetail::default()).then_some(detail)
}

pub(crate) fn transport_error(error: reqwest::Error, phase: ProviderTransportPhase) -> Error {
    let cause = if error.is_timeout() {
        ProviderTransportKind::Timeout
    } else if error.is_connect() {
        ProviderTransportKind::Connect
    } else if error.is_request() {
        ProviderTransportKind::Request
    } else if error.is_body() {
        ProviderTransportKind::Body
    } else if error.is_decode() {
        ProviderTransportKind::Decode
    } else {
        ProviderTransportKind::Other
    };
    Error::ProviderDetailed {
        reason: ProviderFailure::Transport,
        detail: ProviderDiagnostic::Transport {
            phase,
            cause,
            network: network_detail(&error),
            status: error.status().map(|status| status.as_u16()),
            client_request_id: None,
        },
    }
}

pub(crate) fn http_error(reason: ProviderFailure, status: u16) -> Error {
    Error::ProviderDetailed {
        reason,
        detail: ProviderDiagnostic::HttpStatus {
            status,
            client_request_id: None,
        },
    }
}

pub(crate) fn transport_timeout(phase: ProviderTransportPhase) -> Error {
    Error::ProviderDetailed {
        reason: ProviderFailure::Timeout,
        detail: ProviderDiagnostic::Transport {
            phase,
            cause: ProviderTransportKind::Timeout,
            network: None,
            status: None,
            client_request_id: None,
        },
    }
}

/// The correlation ID is generated by Exec, not read from a provider payload.
pub(crate) fn with_http_context(mut error: Error, status: Option<u16>, id: Uuid) -> Error {
    if let (Error::Provider(reason), Some(status)) = (&error, status) {
        error = http_error(*reason, status);
    }
    if let Error::ProviderDetailed { detail, .. } = &mut error {
        match detail {
            ProviderDiagnostic::Rejection(detail) => detail.client_request_id = Some(id),
            ProviderDiagnostic::HttpStatus {
                client_request_id, ..
            } => {
                *client_request_id = Some(id);
            }
            ProviderDiagnostic::Transport {
                status: actual,
                client_request_id,
                ..
            }
            | ProviderDiagnostic::ResponseEvent {
                status: actual,
                client_request_id,
                ..
            } => {
                *actual = status.or(*actual);
                *client_request_id = Some(id);
            }
        }
    }
    error
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::DiagnosticFailure;
    use futures_util::StreamExt;
    use std::time::Duration;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    fn assert_redacted(error: Error, phase: ProviderTransportPhase, cause: ProviderTransportKind) {
        assert!(matches!(error, Error::ProviderDetailed {
            reason: ProviderFailure::Transport,
            detail: ProviderDiagnostic::Transport { phase: actual_phase, cause: actual_cause, .. },
        } if actual_phase == phase && actual_cause == cause));
        let wire = serde_json::to_string(&DiagnosticFailure::from(&error)).unwrap();
        for private in ["private-key", "private-prompt", "127.0.0.1", "http:"] {
            assert!(!wire.contains(private));
            assert!(!format!("{error:?}").contains(private));
            assert!(!error.to_string().contains(private));
        }
    }

    #[tokio::test]
    async fn classifies_connection_failure_without_retaining_url() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        drop(listener);
        let error = reqwest::Client::builder()
            .no_proxy()
            .build()
            .unwrap()
            .get(format!("http://{address}/private-prompt?token=private-key"))
            .send()
            .await
            .unwrap_err();
        let error = transport_error(error, ProviderTransportPhase::Send);
        assert!(matches!(
            error,
            Error::ProviderDetailed {
                detail: ProviderDiagnostic::Transport {
                    network: Some(ProviderNetworkDetail {
                        io_kind: Some(ProviderIoKind::ConnectionRefused),
                        os_error: Some(libc::ECONNREFUSED),
                        ..
                    }),
                    status: None,
                    ..
                },
                ..
            }
        ));
        assert_redacted(
            error,
            ProviderTransportPhase::Send,
            ProviderTransportKind::Connect,
        );
    }

    #[tokio::test]
    async fn distinguishes_header_timeout_from_truncated_body() {
        for truncate in [false, true] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let server = tokio::spawn(async move {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut bytes = [0; 4096];
                assert!(socket.read(&mut bytes).await.unwrap() > 0);
                if truncate {
                    socket
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\nprivate-prompt")
                        .await
                        .unwrap();
                } else {
                    std::future::pending::<()>().await;
                }
            });
            let client = reqwest::Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(2))
                .build()
                .unwrap();
            let request = client
                .get(format!("http://{address}/?token=private-key"))
                .send()
                .await;
            if truncate {
                let mut body = request.unwrap().bytes_stream();
                let error = loop {
                    match body.next().await {
                        Some(Err(error)) => break error,
                        Some(Ok(_)) => continue,
                        None => panic!("truncated body must fail"),
                    }
                };
                let classified = transport_error(error, ProviderTransportPhase::Body);
                assert_redacted(
                    classified,
                    ProviderTransportPhase::Body,
                    ProviderTransportKind::Decode,
                );
            } else {
                assert_redacted(
                    transport_error(request.unwrap_err(), ProviderTransportPhase::Send),
                    ProviderTransportPhase::Send,
                    ProviderTransportKind::Timeout,
                );
            }
            server.abort();
        }
    }

    #[test]
    fn builder_errors_do_not_expose_invalid_credentials() {
        let error = reqwest::Client::new()
            .get("https://example.invalid/private-prompt")
            .header("Authorization", "Bearer private-key\n")
            .build()
            .unwrap_err();
        assert_redacted(
            transport_error(error, ProviderTransportPhase::Setup),
            ProviderTransportPhase::Setup,
            ProviderTransportKind::Other,
        );
    }
}
