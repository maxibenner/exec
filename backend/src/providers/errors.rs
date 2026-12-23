//! Shared error envelopes for inference and provider services. OAuth and
//! device responses are never interpreted as user-facing provider messages.
use super::{HttpResponse, response_stream::read_json};
use crate::{
    Error, ProviderDiagnostic, ProviderFailure as Failure, ProviderResponseEvent as Event, Result,
    provider_diagnostics::{ProviderRejection, http_error},
};
use serde_json::Value;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

pub(super) fn status_failure(status: u16) -> Failure {
    match status {
        401 | 403 => Failure::Authentication,
        402 => Failure::Quota,
        408 | 504 => Failure::Timeout,
        429 => Failure::RateLimit,
        400..=499 => Failure::Request,
        _ => Failure::Transport,
    }
}

fn classify(code: Option<&str>, fallback: Failure) -> Failure {
    match code {
        Some("insufficient_quota" | "billing_hard_limit_reached" | "insufficient_balance") => {
            Failure::Quota
        }
        Some("rate_limit_exceeded" | "rate_limit_error" | "usage_limit_reached") => {
            Failure::RateLimit
        }
        Some("invalid_api_key" | "authentication_error") => Failure::Authentication,
        Some(
            "invalid_prompt"
            | "invalid_request_error"
            | "context_length_exceeded"
            | "model_not_found"
            | "invalid_value",
        ) => Failure::Request,
        Some("max_output_tokens" | "content_filter" | "length") => Failure::IncompleteResponse,
        _ => fallback,
    }
}

/// The private values are only borrowed during decoding, never stored in Error.
#[derive(Default)]
pub(super) struct Errors<'a> {
    status: u16,
    request_id: Option<String>,
    private: &'a [&'a str],
}
impl<'a> Errors<'a> {
    pub(super) fn new(response: &HttpResponse, private: &'a [&'a str]) -> Self {
        Self {
            status: response.status,
            request_id: response.request_id.clone(),
            private,
        }
    }

    // Apply this to *all* fields, including request IDs from headers. Reject
    // questionable values rather than partially masking a secret or sign-in link.
    fn sensitive(&self, value: &str) -> bool {
        if self
            .private
            .iter()
            .any(|s| !s.is_empty() && value.contains(s))
        {
            return true;
        }
        let lower = value.to_ascii_lowercase();
        [
            "@",
            "://",
            "www.",
            "http:",
            "https:",
            "data:",
            "bearer",
            "authorization",
            "cookie",
            "password",
            "secret",
            "private key",
            "private-key",
            "api-key-",
            "api_key_",
            "token-",
            "token_",
            "auth0|",
            "proj-",
            "org:",
            "access_token",
            "refresh_token",
            "id_token",
            "session_token",
            "sk-",
            "sk_",
            "rk-",
            "sess-",
            "eyj",
            "org-",
            "org_",
            "proj_",
            "acct-",
            "acct_",
            "user-",
            "user_",
            "account-",
            "account_",
            "authentication_url",
            "device_code",
        ]
        .iter()
        .any(|p| lower.contains(p))
    }

    fn identifier(&self, value: &str, param: bool) -> Option<String> {
        (!value.is_empty()
            && value.len() <= 128
            && value.bytes().all(|b| {
                b.is_ascii_alphanumeric() || b"_.-".contains(&b) || (param && b"[]".contains(&b))
            })
            && !self.sensitive(value))
        .then(|| value.to_owned())
    }

    fn message(&self, text: &str) -> Option<String> {
        // Bound before allocating or scanning. Reject structured payloads,
        // control characters and bidi overrides. Keep ordinary Unicode text.
        let invalid = |c: char| {
            (c.is_control() && !c.is_ascii_whitespace())
                || matches!(c, '<' | '>' | '{' | '}' | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        };
        if text.len() > 4096 || text.chars().any(invalid) {
            return None;
        }
        let line = text.split_whitespace().collect::<Vec<_>>().join(" ");
        let mut safe = String::new();
        // For example, keep a quota explanation but not the following URL.
        for sentence in line.split_inclusive(". ") {
            let lower = sentence.to_ascii_lowercase();
            if self.sensitive(sentence)
                || [
                    "account",
                    "organization",
                    "organisation",
                    "api key",
                    "api_key",
                    "api-key",
                    "token:",
                    "token=",
                    "token is",
                    "key:",
                    "key=",
                    "credential:",
                    "session id",
                    "user:",
                    "user=",
                    "username",
                    "project:",
                    "subscription:",
                    "balance is",
                    "access token",
                    "refresh token",
                    "sign in",
                    "sign-in",
                    "login",
                    "user id",
                    "project id",
                    "balance:",
                    "email",
                    "phone",
                ]
                .iter()
                .any(|p| lower.contains(p))
                || sentence
                    .split(|c: char| !c.is_ascii_alphanumeric())
                    .any(|part| part.len() >= 32)
            {
                break;
            }
            safe.push_str(sentence);
        }
        let safe = safe.trim();
        if safe.is_empty() {
            return None;
        }
        if safe.len() > 1024 {
            return Some(format!("{}…", &safe[..safe.floor_char_boundary(1021)]));
        }
        Some(safe.into())
    }

    pub(super) fn rejection(
        &self,
        value: &Value,
        event: Option<Event>,
        fallback: Failure,
    ) -> Error {
        let response = &value["response"];
        let incomplete = &response["incomplete_details"];
        let sources = [
            &response["error"],
            &value["error"],
            incomplete,
            value,
            response,
        ];
        let field = |key: &str| {
            sources
                .iter()
                .find_map(|v| v.get(key).filter(|v| !v.is_null()))
        };
        let message = field("message")
            .and_then(Value::as_str)
            .and_then(|s| self.message(s));
        let code = field("code")
            .or_else(|| incomplete.get("reason"))
            .and_then(|v| match v {
                Value::String(code) => self.identifier(code, false),
                Value::Number(n) => n
                    .as_i64()
                    .and_then(|n| self.identifier(&n.to_string(), false)),
                _ => None,
            });
        let param = field("param")
            .and_then(Value::as_str)
            .and_then(|s| self.identifier(s, true));
        let request_id = [
            self.request_id.as_deref(),
            field("request_id").and_then(Value::as_str),
        ]
        .into_iter()
        .flatten()
        .find_map(|s| self.identifier(s, false));
        let status = if (200..300).contains(&self.status) {
            field("status_code")
                .or_else(|| field("status"))
                .and_then(Value::as_u64)
                .filter(|n| (400..=599).contains(n))
                .map_or(self.status, |s| s as u16)
        } else {
            self.status
        };
        let reason = classify(
            code.as_deref(),
            if status >= 400 {
                status_failure(status)
            } else {
                fallback
            },
        );
        if event.is_none()
            && message.is_none()
            && code.is_none()
            && param.is_none()
            && request_id.is_none()
        {
            return http_error(reason, status);
        }
        Error::ProviderDetailed {
            reason,
            detail: ProviderDiagnostic::Rejection(Box::new(ProviderRejection {
                status,
                event,
                code,
                message,
                param,
                request_id,
                client_request_id: None,
            })),
        }
    }

    pub(super) fn check_json(&self, value: &Value) -> Result<()> {
        if value["error"].is_object() || value["type"] == "error" {
            return Err(self.rejection(value, Some(Event::Error), Failure::FailedResponse));
        }
        if !value["error"].is_null() {
            // Never quote an unstructured `error` string, even from a 2xx reply.
            return Err(http_error(Failure::FailedResponse, self.status));
        }
        Ok(())
    }

    /// A known rejection wins over a broken, oversized or stalled error body.
    /// A JSON error returned instead of a successful SSE stream is also terminal.
    pub(super) async fn check_http(
        &self,
        response: HttpResponse,
        stream: bool,
        cancel: &CancellationToken,
        deadline: Option<tokio::time::Instant>,
    ) -> Result<HttpResponse> {
        let success = (200..300).contains(&response.status);
        let json = response
            .content_type
            .as_deref()
            .and_then(|s| s.split(';').next())
            .is_some_and(|s| s.trim().eq_ignore_ascii_case("application/json"));
        if success && !(stream && json) {
            return Ok(response);
        }
        let body_limit = tokio::time::Instant::now() + Duration::from_secs(1);
        let deadline = deadline.map_or(body_limit, |d| d.min(body_limit));
        let value = tokio::select! { biased;
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            result = tokio::time::timeout_at(deadline, read_json(response.body)) => match result {
                Ok(Ok(value)) => value,
                Ok(Err(Error::Cancelled)) => return Err(Error::Cancelled),
                _ => Value::Null,
            }
        };
        if success {
            self.check_json(&value)?;
            return Err(http_error(Failure::UnexpectedContentType, response.status));
        }
        Err(self.rejection(&value, None, status_failure(response.status)))
    }
}
