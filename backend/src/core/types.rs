use super::{AccountBalance, WebSearchResult};
use crate::Result;
use async_trait::async_trait;
use futures_util::stream::BoxStream;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::{
    collections::{BTreeMap, HashMap},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;

pub type Arguments = Map<String, Value>;
pub fn new_id() -> String {
    uuid::Uuid::new_v4().to_string()
}
pub fn valid_id(id: &str) -> bool {
    id.len() == 36
        && uuid::Uuid::parse_str(id).is_ok()
        && [8, 13, 18, 23].iter().all(|&i| id.as_bytes()[i] == b'-')
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ResourceKind {
    Image,
    File,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ResourceRef {
    pub id: String,
    #[serde(rename = "callID")]
    pub call_id: String,
    pub kind: ResourceKind,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub arguments: Arguments,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ToolDefinition {
    pub name: String,
    pub description: String,
    pub parameters: Arguments,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ToolOutcome {
    /// Persisted delegation progress, never a provider-visible result.
    Running,
    Completed,
    Denied,
    Failed,
    Interrupted,
    NotExecuted,
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum MessageStatus {
    Streaming,
    Completed,
    Failed,
    Interrupted,
}
/// Display-only UTF-8 byte offsets into the exact (expanded) user message text.
/// The untagged struct variant accepts JSON objects, not positional arrays.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(untagged, deny_unknown_fields)]
pub enum PasteRange {
    Bytes { start: usize, length: usize },
}

pub(crate) fn validate_paste_ranges(text: &str, ranges: &[PasteRange]) -> Result<()> {
    let mut previous_end = 0;
    for &PasteRange::Bytes { start, length } in ranges {
        let end = start
            .checked_add(length)
            .filter(|&end| length > 0 && start >= previous_end && text.get(start..end).is_some())
            .ok_or(crate::Error::Invalid("Invalid paste ranges."))?;
        previous_end = end;
    }
    Ok(())
}

/// File IDs on the wire, resolved references when accepting the message.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct UserInput<F> {
    pub text: String,
    #[serde(default)]
    pub images: Vec<super::ImageRef>,
    #[serde(default)]
    pub files: Vec<F>,
    #[serde(default)]
    pub paste_ranges: Vec<PasteRange>,
    #[serde(default)]
    pub audio: Vec<String>,
}

impl<F> UserInput<F> {
    pub fn new(text: String, images: Vec<super::ImageRef>, files: Vec<F>) -> Self {
        Self {
            text,
            images,
            files,
            paste_ranges: vec![],
            audio: vec![],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "role", rename_all = "snake_case")]
pub enum Message {
    User {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        images: Vec<super::ImageRef>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        files: Vec<super::FileRef>,
        /// Ordered subset of files explicitly selected for native audio input.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        audio: Vec<String>,
        /// Opaque provider/account stamp captured for this selection, never credentials.
        #[serde(
            rename = "audioAccount",
            default,
            skip_serializing_if = "Option::is_none"
        )]
        audio_account: Option<String>,
        #[serde(rename = "pasteRanges", default, skip_serializing_if = "Vec::is_empty")]
        paste_ranges: Vec<PasteRange>,
        id: String,
        text: String,
    },
    Assistant {
        id: String,
        text: String,
        calls: Vec<ToolCall>,
        status: MessageStatus,
    },
    Tool {
        id: String,
        #[serde(rename = "callID")]
        call_id: String,
        text: String,
        outcome: ToolOutcome,
        details: Option<ToolDetails>,
    },
}
impl Message {
    pub(crate) fn has_audio(&self) -> bool {
        matches!(self, Self::User { audio, .. } if !audio.is_empty())
    }
    /// Runtime-owned call IDs reserve this namespace for transcript-only activity.
    /// Both halves use ordinary wire roles so existing clients can render them.
    pub fn is_compaction(&self) -> bool {
        match self {
            Self::Assistant { calls, .. } => {
                calls.len() == 1
                    && calls[0].name == "compact"
                    && calls[0].id.starts_with("compaction:")
            }
            Self::Tool { call_id, .. } => call_id.starts_with("compaction:"),
            _ => false,
        }
    }
    /// Keep in-flight and transcript-only activity out of provider messages and IDs.
    /// Failed/interrupted replies remain context, explicitly marked as incomplete.
    pub fn in_context(&self) -> bool {
        !self.is_compaction()
            && !matches!(
                self,
                Self::Tool {
                    outcome: ToolOutcome::Running,
                    ..
                } | Self::Assistant {
                    status: MessageStatus::Streaming,
                    ..
                }
            )
    }
    pub fn is_incomplete_reply(&self) -> bool {
        matches!(
            self,
            Self::Assistant {
                status: MessageStatus::Failed | MessageStatus::Interrupted,
                ..
            }
        )
    }
    pub fn id(&self) -> &str {
        match self {
            Self::User { id, .. } | Self::Assistant { id, .. } | Self::Tool { id, .. } => id,
        }
    }
    /// Selectable tool inputs: user attachments and completed public image results.
    /// A publication reuses an existing reference; an inspection grants no new input.
    pub fn images(&self) -> &[super::ImageRef] {
        match self {
            Self::User { images, .. } => images,
            Self::Tool {
                outcome: ToolOutcome::Completed,
                details: Some(ToolDetails::Image { image, .. }),
                ..
            } => std::slice::from_ref(image),
            _ => &[],
        }
    }
    pub fn text(&self) -> &str {
        match self {
            Self::User { text, .. } | Self::Assistant { text, .. } | Self::Tool { text, .. } => {
                text
            }
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "role", rename_all = "snake_case")]
pub enum ContextMessage {
    /// Trusted runtime policy, never sourced from transcript text or tool output.
    ToolAvailability {
        enabled: Vec<String>,
    },
    User {
        text: String,
    },
    Assistant {
        text: String,
        calls: Vec<ToolCall>,
    },
    Tool {
        #[serde(rename = "callID")]
        call_id: String,
        text: String,
        outcome: ToolOutcome,
    },
}
/// Adapters encode this application-owned policy using a trusted instruction role.
pub fn tool_availability_instruction(enabled: &[String]) -> String {
    format!(
        "Runtime tool availability (replaces earlier availability): enabled tools = {}. Only these tools may be called; all other catalog tools are unavailable. An empty list means no tools may be called. Tool definitions describe capabilities, not permission to use them. This policy does not grant approval or change retry/cancellation rules.",
        serde_json::to_string(enabled).expect("tool names serialize")
    )
}
pub fn context(messages: &[Message]) -> Vec<ContextMessage> {
    messages
        .iter()
        .filter(|m| m.in_context())
        .filter_map(|m| match m {
            Message::User { text, files, audio, images, .. } => Some(ContextMessage::User {
                text: super::image_context(&super::file_context(text, files, audio), images),
            }),
            Message::Assistant {
                text,
                calls,
                status: MessageStatus::Completed,
                ..
            } => Some(ContextMessage::Assistant {
                text: text.clone(),
                calls: calls.clone(),
            }),
            Message::Assistant {
                text,
                status: status @ (MessageStatus::Failed | MessageStatus::Interrupted),
                ..
            } => {
                let status = if *status == MessageStatus::Failed {
                    "failed"
                } else {
                    "was interrupted"
                };
                Some(ContextMessage::Assistant {
                    text: format!(
                        "[This assistant response {status} before completion. Any partial text below is incomplete. No tool calls from this response were executed.]\n{text}"
                    ),
                    // Never replay unfinalized calls from an incomplete response.
                    calls: vec![],
                })
            }
            Message::Tool {
                call_id,
                text,
                outcome,
                ..
            } => Some(ContextMessage::Tool {
                call_id: call_id.clone(),
                text: text.clone(),
                outcome: *outcome,
            }),
            _ => None,
        })
        .collect()
}
pub(crate) const AUDIO_ACCOUNT_MISMATCH: &str = "Audio selection does not belong to this account.";
pub(crate) const AUDIO_UNAVAILABLE: &str =
    "\n[Audio contents are unavailable to this model. Do not claim to have heard them.]";

/// Admission metadata follows stable message IDs through request projections.
/// Also binds transient inspection frames (even without audio) to their recipient.
#[derive(Clone)]
pub struct AudioAdmission {
    pub account: String,
    pub required: bool,
}
#[derive(Clone)]
pub struct ProviderRequest {
    /// Stable IDs parallel to provider-visible context messages; never provider wire identifiers.
    pub message_ids: Vec<String>,
    /// Terminal incomplete replies have no finalized opaque provider output.
    pub incomplete_message_ids: std::collections::HashSet<String>,
    pub images: std::collections::BTreeMap<usize, Vec<super::ImageInput>>,
    /// Native audio keyed by provider-visible user or completed tool result index.
    pub audio: std::collections::BTreeMap<usize, Vec<super::AudioInput>>,
    pub audio_admissions: HashMap<String, AudioAdmission>,
    pub model: String,
    pub messages: Vec<ContextMessage>,
    pub instructions: String,
    pub effort: Option<String>,
    pub provider_state: Option<Value>,
    pub tools: Vec<ToolDefinition>,
    pub cancel: CancellationToken,
}
impl ProviderRequest {
    pub(crate) fn validate_media_rows(&self) -> Result<()> {
        for &index in self.audio.keys().chain(self.images.keys()) {
            if !matches!(
                self.messages.get(index),
                Some(
                    ContextMessage::User { .. }
                        | ContextMessage::Tool {
                            outcome: ToolOutcome::Completed,
                            ..
                        }
                )
            ) {
                return Err(crate::Error::Invalid(
                    "Media requires a user message or completed tool result.",
                ));
            }
        }
        Ok(())
    }

    pub(crate) fn inspection_images(&self) -> impl Iterator<Item = (usize, &AudioAdmission)> {
        self.images.keys().filter_map(move |&i| {
            let ContextMessage::Tool { .. } = self.messages.get(i)? else {
                return None;
            };
            Some((i, self.audio_admissions.get(self.message_ids.get(i)?)?))
        })
    }
}

/// Transient, mutually exclusive display hints. Never part of the conversation record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ResponseActivity {
    Gap,
    ToolArguments,
}
#[derive(Debug, Clone, PartialEq)]
pub enum ProviderEvent {
    Text(String),
    TextSnapshot(String),
    /// A structured transition to non-visible response work; not inferred from silence or prose.
    ResponseGap,
    /// A tool call is being drafted. Carries no call identity or data;
    /// it is neither a staged call nor authorization to execute one.
    ToolArgumentActivity,
    ToolCall(ToolCall),
    Metadata {
        state: Option<Value>,
        usage: Option<TokenUsage>,
    },
    /// A complete response. With no tools or pending input, the operation may settle.
    Done,
    /// A complete but explicitly intermediate response. Advance to the next model
    /// decision within the same operation and step budget, even without tool calls.
    /// Never emit this for a truncated/failed stream or infer it from response text.
    Continue,
}
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TokenUsage {
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub total_tokens: Option<u64>,
}
impl TokenUsage {
    pub fn valid(&self) -> bool {
        [self.input_tokens, self.output_tokens, self.total_tokens]
            .into_iter()
            .flatten()
            .all(|n| n <= 1_000_000_000)
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ChatEffort {
    pub id: String,
    pub name: String,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ChatModel {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub efforts: Vec<ChatEffort>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepts_images: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepts_audio: Option<bool>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProviderConnection {
    pub id: String,
    pub name: String,
    pub connected: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    pub source: String,
    pub manageable: bool,
    pub blocked: bool,
}
pub(crate) fn provider_display_name(value: &str) -> Result<String> {
    let name = value.trim();
    if name.is_empty() || name.len() > 128 || value.chars().any(char::is_control) {
        return Err(crate::Error::Invalid(
            "Use a provider display name of 1–128 UTF-8 bytes without control characters.",
        ));
    }
    Ok(name.into())
}

#[async_trait]
pub trait ChatProvider: Send + Sync {
    /// Local routing identity, including adapters accepting unqualified model IDs.
    fn provider_id(&self, model: &str) -> Option<String> {
        model
            .split_once('/')
            .map(|(id, _)| id.to_owned())
            .or_else(|| self.connections().first().map(|c| c.id.clone()))
    }
    fn image_generation_provider_id(&self) -> Option<String> {
        self.supports_image_generation()
            .then(|| self.connections().first().map(|c| c.id.clone()))
            .flatten()
    }
    async fn prepare_model(&self, _model: &str, _cancel: CancellationToken) -> Result<()> {
        Ok(())
    }
    /// Original request indices whose images are needed by the adapter, in order.
    /// Selection must be local and side-effect free; opaque context stays adapter-owned.
    /// The default retains all images. Adapters may exclude context already summarized.
    fn image_context_indices(&self, request: &ProviderRequest) -> Result<Vec<usize>> {
        Ok((0..request.message_ids.len()).collect())
    }
    /// Compaction may summarize only an older prefix; avoid loading retained images.
    fn compaction_image_context_indices(&self, request: &ProviderRequest) -> Result<Vec<usize>> {
        self.image_context_indices(request)
    }
    /// Local catalog metadata for schema projection, not authorization to send bytes.
    fn advertised_model(&self, _model: &str) -> Option<ChatModel> {
        None
    }
    async fn accepts_images(&self, _model: &str, _cancel: CancellationToken) -> Result<bool> {
        Ok(false)
    }
    /// Local stamp for the intended audio or inspection recipient, not a capability grant.
    /// Never return credentials or personal IDs.
    fn audio_account(&self, _model: &str) -> Option<String> {
        None
    }
    /// A positive capability attests to the account that supplied the catalog.
    async fn audio_grant(
        &self,
        _model: &str,
        _cancel: CancellationToken,
    ) -> Result<Option<String>> {
        Ok(None)
    }
    async fn accepts_audio(&self, model: &str, cancel: CancellationToken) -> Result<bool> {
        Ok(self.audio_grant(model, cancel).await?.is_some())
    }
    fn supports_image_generation(&self) -> bool {
        false
    }
    /// Image-provider capability, independent of the selected chat model's vision support.
    /// Zero means text-to-image only (or no image generation).
    fn max_image_generation_inputs(&self) -> usize {
        0
    }
    fn image_generation_available(&self) -> bool {
        self.supports_image_generation()
            && (self.connections().is_empty() || self.connections().iter().any(|c| c.connected))
    }
    async fn generate_image(
        &self,
        _input: super::ImageGeneration,
        _cancel: CancellationToken,
    ) -> Result<super::GeneratedImage> {
        Err(crate::Error::Provider(crate::ProviderFailure::Unsupported))
    }

    fn metadata_identity(&self, _provider: &str) -> Option<String> {
        None
    }
    async fn connect(
        &self,
        _provider: &str,
        _method: super::ConnectionMethod,
        _challenge: tokio::sync::oneshot::Sender<super::AuthenticationChallenge>,
        _cancel: CancellationToken,
    ) -> Result<()> {
        Err(crate::Error::Provider(crate::ProviderFailure::Unsupported))
    }
    async fn add_sign_in_account(
        &self,
        _kind: &str,
        _id: &str,
        _name: String,
        _method: super::ConnectionMethod,
        _challenge: tokio::sync::oneshot::Sender<super::AuthenticationChallenge>,
        _cancel: CancellationToken,
    ) -> Result<()> {
        Err(crate::Error::Invalid(
            "Named sign-in accounts are not supported.",
        ))
    }
    async fn add_key_account(
        &self,
        _kind: &str,
        _id: &str,
        _name: String,
        _key: String,
    ) -> Result<()> {
        Err(crate::Error::Invalid(
            "Named API-key accounts are not supported.",
        ))
    }
    async fn rename_account(&self, _id: &str, _name: String) -> Result<()> {
        Err(crate::Error::Invalid("Provider rename is not supported."))
    }
    async fn settle(&self) {}
    async fn account_usage(
        &self,
        _provider: &str,
        _cancel: CancellationToken,
    ) -> Result<super::AccountUsage> {
        Err(crate::Error::Provider(crate::ProviderFailure::Unsupported))
    }
    /// Retain only opaque state compatible with a fork's completed context.
    /// This is a local transformation, never provider I/O. Unknown formats are dropped.
    fn fork_state(
        &self,
        _state: Value,
        _message_ids: &[String],
        _messages: &[ContextMessage],
    ) -> Result<Option<Value>> {
        Ok(None)
    }
    fn context_window(&self, _model: &str) -> Option<u64> {
        None
    }
    fn supports_compaction(&self, _model: &str) -> bool {
        false
    }
    /// Explicit opt-in to the registry's shared text-summary strategy when native
    /// compaction is unavailable. Summarization uses this adapter and model only.
    fn supports_summary_compaction(&self, _model: &str) -> bool {
        false
    }
    /// Earlier triggers leave room for providers which summarize through ordinary inference.
    fn auto_compaction_threshold_percent(&self, _model: &str) -> u64 {
        95
    }
    async fn compact(&self, _request: ProviderRequest) -> Result<Value> {
        Err(crate::Error::Provider(crate::ProviderFailure::Unsupported))
    }

    fn metadata_freshness(&self) -> Vec<super::MetadataFreshness> {
        vec![]
    }
    fn model_warnings(&self) -> Vec<String> {
        vec![]
    }
    fn supports_web_search(&self) -> bool {
        false
    }
    /// Local capability/connection check only: never discover models or obtain credentials.
    /// Routing providers override this to inspect only the selected route.
    fn web_search_availability(&self, model: &str) -> RuntimeToolAvailability {
        if model.is_empty() {
            RuntimeToolAvailability::unavailable("Select a model.")
        } else if !super::valid_model_id(model) || !self.supports_web_search() {
            RuntimeToolAvailability::unavailable(
                "Search is not supported by the selected provider.",
            )
        } else {
            let connections = self.connections();
            if !connections.is_empty() && !connections.iter().any(|c| c.connected && !c.blocked) {
                RuntimeToolAvailability::unavailable("Connect the selected search provider.")
            } else {
                RuntimeToolAvailability::available()
            }
        }
    }
    async fn search_web(
        &self,
        _model: &str,
        _query: String,
        _cancel: CancellationToken,
    ) -> Result<WebSearchResult> {
        Err(crate::Error::Provider(crate::ProviderFailure::Unsupported))
    }
    async fn account_balances(
        &self,
        _provider: &str,
        _cancel: CancellationToken,
    ) -> Result<Vec<AccountBalance>> {
        Err(crate::Error::Provider(crate::ProviderFailure::Unsupported))
    }
    fn connections(&self) -> Vec<ProviderConnection> {
        vec![]
    }
    /// Locally exclude new provider requests for an owned disconnect transaction.
    /// The returned reservation must remain alive through cleanup and credential persistence.
    fn reserve_disconnect(&self, _provider: &str) -> Result<Box<dyn Send>> {
        Ok(Box::new(()))
    }
    async fn set_credential(&self, _provider: &str, _credential: Option<String>) -> Result<()> {
        Err(crate::Error::Invalid(
            "This provider's credentials are externally managed.",
        ))
    }
    /// Implementations must cooperate with cancellation and never retry inference.
    fn stream(&self, request: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>>;
    async fn models(&self, _cancel: CancellationToken) -> Result<Vec<ChatModel>> {
        Ok(vec![])
    }
}
/// Read-only readiness for the adapter a client would bind before its next turn.
/// This is never carried into execution or persisted as capture authorization.
#[derive(Clone)]
pub enum CapturePreview {
    Frontend(String),
    Remote,
}
#[derive(Clone)]
pub struct ToolContext {
    /// Runtime-owned allowlist from consumed history, never pending or cleanup-only assets.
    pub available_images: Vec<super::ImageRef>,
    /// Consumed, conversation-owned attachments. This is never a model-supplied path list.
    pub available_files: Vec<super::FileRef>,
    pub session_dir: std::path::PathBuf,
    pub shell_enabled: bool,
    pub conversation_id: String,
    /// Metadata preview only; runtime contexts must leave this unset.
    pub capture_preview: Option<CapturePreview>,
    pub operation_id: String,
    pub search_model: Option<String>,
    pub call_id: String,
    pub model: String,
    pub workspace: String,
    pub cancel: CancellationToken,
}
impl ToolContext {
    /// Read-only capability preview, not an operation or a fabricated conversation.
    pub(crate) fn idle(
        conversation_id: String,
        model: String,
        search_model: Option<String>,
        workspace: String,
        capture_preview: Option<CapturePreview>,
    ) -> Self {
        Self {
            available_images: vec![],
            available_files: vec![],
            session_dir: Default::default(),
            shell_enabled: false,
            conversation_id,
            capture_preview,
            operation_id: String::new(),
            call_id: String::new(),
            model,
            search_model,
            workspace,
            cancel: CancellationToken::new(),
        }
    }
}

/// Runtime capability only, independent of saved tool selection and approval policy.
/// Reasons are fixed application strings, never provider errors or account details.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RuntimeToolAvailability {
    pub available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}
impl RuntimeToolAvailability {
    pub fn available() -> Self {
        Self {
            available: true,
            reason: None,
        }
    }
    pub fn unavailable(reason: &'static str) -> Self {
        Self {
            available: false,
            reason: Some(reason.into()),
        }
    }
}

pub(crate) fn runtime_tool_availability(
    names: &[String],
    tools: &HashMap<String, Arc<dyn Tool>>,
    context: &ToolContext,
) -> BTreeMap<String, RuntimeToolAvailability> {
    names
        .iter()
        .map(|name| {
            let status = tools.get(name).map_or_else(
                || RuntimeToolAvailability::unavailable("Not provided by this backend."),
                |tool| tool.availability(context),
            );
            (name.clone(), status)
        })
        .collect()
}

pub(crate) const MAX_DELEGATED_AGENTS_PER_TURN: usize = 16;
pub const MAX_DELEGATION_OUTPUT_BYTES: usize = 32 * 1024;
// Leave space for a terminal interruption/failure notice without discarding results.
pub(crate) const DELEGATION_RESULT_BYTES: usize = MAX_DELEGATION_OUTPUT_BYTES - 256;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DelegationResult {
    /// Zero-based position in the original task list, not completion order.
    pub task_index: usize,
    pub session_id: String,
    pub outcome: ToolOutcome,
    pub text: String,
}

pub(crate) fn append_delegation_notice(text: &mut String, notice: &str) {
    let notice = format!("\n\n{notice}");
    let mut end = notice
        .len()
        .min(MAX_DELEGATION_OUTPUT_BYTES.saturating_sub(text.len()));
    while !notice.is_char_boundary(end) {
        end -= 1;
    }
    text.push_str(&notice[..end]);
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(
    tag = "type",
    rename_all = "snake_case",
    rename_all_fields = "camelCase"
)]
pub enum ToolDetails {
    Site {
        path: String,
        root: Option<String>,
        preferred_height: Option<u32>,
    },
    Delegation {
        total: usize,
        results: Vec<DelegationResult>,
    },
    Windows {
        windows: Vec<super::WindowInfo>,
    },
    Image {
        image: super::ImageRef,
        origin: String,
    },
    Edit {
        path: String,
        diff: String,
        truncated: bool,
    },
    Search {
        result: super::WebSearchResult,
    },
    Page {
        content: super::FetchedContent,
    },
}
/// One decision's native inputs. Never part of a message, resource, or checkpoint.
#[derive(Default)]
pub struct InspectionMedia {
    pub images: Vec<super::ImageInput>,
    pub audio: Vec<super::AudioInput>,
}

pub struct ToolOutput {
    /// Only successful inspection calls can supply transient native inputs.
    pub media: Option<InspectionMedia>,
    pub text: String,
    pub details: Option<ToolDetails>,
}
#[async_trait]
pub trait PreparedTool: Send {
    fn details(&self) -> Option<ToolDetails> {
        None
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        let details = self.details();
        let text = self.execute().await?;
        Ok(ToolOutput {
            text,
            details,
            media: None,
        })
    }
    fn resources(&self) -> Vec<ResourceRef> {
        vec![]
    }
    fn approval(&self) -> Option<&str>;
    /// Remember explicit manual consent only after the runner accepts approval.
    fn approval_granted(&self) -> Result<()> {
        Ok(())
    }
    /// Ownership is consumed so a prepared side effect cannot accidentally run twice.
    async fn execute(self: Box<Self>) -> Result<String>;
}
/// Constraints checked for the whole response before any tool is prepared.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ToolExecutionPolicy {
    #[default]
    Standard,
    /// Must be the only call in a response, with a model step left for its result.
    StandaloneWithContinuation,
}
#[async_trait]
pub trait Tool: Send + Sync {
    /// Installed capability for the legacy service health flag; not execution authority.
    /// Scoped executors override the default for standalone workspace tool names.
    fn supports_workspace(&self) -> bool {
        matches!(
            self.definition().name.as_str(),
            "list_files" | "read_file" | "search_text" | "edit_file" | "shell"
        )
    }
    /// Scoped tools can still offer private files without a workspace.
    fn session_only_definition(&self) -> Option<ToolDefinition> {
        None
    }
    /// Tools with model-dependent schemas can specialize the registered definition per turn.
    fn contextual_definition(&self, context: &ToolContext) -> Option<ToolDefinition> {
        if context.workspace.is_empty() {
            self.session_only_definition()
        } else {
            None
        }
    }
    fn execution_policy(&self) -> ToolExecutionPolicy {
        ToolExecutionPolicy::Standard
    }
    /// Local, side-effect-free runtime authority, shared by previews and execution.
    fn availability(&self, context: &ToolContext) -> RuntimeToolAvailability {
        // Library previews have no conversation and describe installed capabilities.
        if context.workspace.is_empty()
            && !context.conversation_id.is_empty()
            && self.supports_workspace()
            && self.session_only_definition().is_none()
        {
            RuntimeToolAvailability::unavailable("Select a workspace.")
        } else {
            RuntimeToolAvailability::available()
        }
    }
    fn available(&self, context: &ToolContext) -> bool {
        self.availability(context).available
    }
    fn definition(&self) -> ToolDefinition;
    /// Optional cleanup after the tool result is durably checkpointed. Never
    /// discard the only copy of a delegated answer before this boundary.
    async fn result_saved(&self, _conversation_id: &str, _call_id: &str) -> Result<()> {
        Ok(())
    }
    async fn prepare(
        &self,
        arguments: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>>;
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum OperationState {
    Running,
    AwaitingApproval,
    Cancelling,
    Completed,
    Failed,
    Interrupted,
}
impl OperationState {
    pub fn active(self) -> bool {
        matches!(
            self,
            Self::Running | Self::AwaitingApproval | Self::Cancelling
        )
    }
}
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum OperationKind {
    Turn,
    Compaction,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Operation {
    pub id: String,
    pub state: OperationState,
    /// Older saved operations do not distinguish replies from compaction.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<OperationKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Approval {
    pub id: String,
    #[serde(rename = "operationID")]
    pub operation_id: String,
    pub call: ToolCall,
    pub description: String,
    pub details: Option<ToolDetails>,
    #[serde(with = "super::record::nullable_workspace")]
    pub workspace: String,
}
/// Catalog projection: never clones or serializes transcript messages or approvals.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ConversationSummary {
    pub id: String,
    pub supports_compaction: bool,
    pub configuration: super::ConversationConfiguration,
    pub pending_input: Vec<Message>,
    pub metadata: super::SessionMetadata,
    pub usage: Option<TokenUsage>,
    pub context_usage: Option<super::ContextUsage>,
    pub resources: Vec<ResourceRef>,
    pub model: String,
    #[serde(with = "super::record::nullable_workspace")]
    pub workspace: String,
    pub can_change_workspace: bool,
    pub operation: Option<Operation>,
    #[serde(rename = "activeToolCallID")]
    pub active_tool_call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_tool_mode: Option<String>,
    pub storage_error: Option<String>,
}
impl ConversationSummary {
    pub(super) fn with_messages(
        self,
        messages: Vec<Message>,
        approval: Option<Approval>,
        response_activity: Option<ResponseActivity>,
    ) -> ConversationSnapshot {
        ConversationSnapshot {
            id: self.id,
            configuration: self.configuration,
            pending_input: self.pending_input,
            metadata: self.metadata,
            usage: self.usage,
            context_usage: self.context_usage,
            resources: self.resources,
            model: self.model,
            supports_compaction: self.supports_compaction,
            workspace: self.workspace,
            can_change_workspace: self.can_change_workspace,
            operation: self.operation,
            active_tool_call_id: self.active_tool_call_id,
            active_tool_name: self.active_tool_name,
            active_tool_mode: self.active_tool_mode,
            storage_error: self.storage_error,
            messages,
            referenced_results: vec![],
            approval,
            response_gap: response_activity == Some(ResponseActivity::Gap),
            generating_tool_arguments: response_activity == Some(ResponseActivity::ToolArguments),
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ConversationSnapshot {
    pub id: String,
    /// Model capability, not current operation eligibility; recomputed by the backend.
    #[serde(default)]
    pub supports_compaction: bool,
    pub configuration: super::ConversationConfiguration,
    pub pending_input: Vec<Message>,
    pub metadata: super::SessionMetadata,
    pub usage: Option<TokenUsage>,
    pub context_usage: Option<super::ContextUsage>,
    pub resources: Vec<ResourceRef>,
    pub model: String,
    #[serde(with = "super::record::nullable_workspace")]
    pub workspace: String,
    /// Advisory eligibility; the mutation rechecks under the conversation lock.
    pub can_change_workspace: bool,
    pub messages: Vec<Message>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub referenced_results: Vec<String>,
    pub operation: Option<Operation>,
    pub approval: Option<Approval>,
    /// The provider explicitly signaled non-visible work between response items.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub response_gap: bool,
    /// A live response is drafting a tool call, not executing a tool.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub generating_tool_arguments: bool,
    #[serde(rename = "activeToolCallID")]
    pub active_tool_call_id: Option<String>,
    /// Derived from the executing call before catalog snapshots strip messages.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_tool_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_tool_mode: Option<String>,
    pub storage_error: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct RuntimeEvent {
    #[serde(rename = "conversationID")]
    pub conversation_id: String,
    #[serde(rename = "operationID")]
    pub operation_id: String,
    #[serde(flatten)]
    pub kind: EventKind,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum EventKind {
    Input {
        #[serde(rename = "messageID")]
        message_id: String,
    },
    Operation {
        state: OperationState,
    },
    Message {
        #[serde(rename = "messageID")]
        message_id: String,
    },
    Text {
        #[serde(rename = "messageID")]
        message_id: String,
        delta: String,
    },
    Approval {
        #[serde(rename = "approvalID")]
        approval_id: Option<String>,
    },
    ToolStarted {
        #[serde(rename = "callID")]
        call_id: String,
    },
    ToolFinished {
        #[serde(rename = "callID")]
        call_id: String,
        #[serde(rename = "messageID")]
        message_id: String,
        outcome: ToolOutcome,
    },
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServiceEvent {
    Snapshot {
        snapshot: ConversationSnapshot,
    },
    Runtime {
        event: RuntimeEvent,
        #[serde(skip_serializing_if = "Option::is_none")]
        snapshot: Option<ConversationSnapshot>,
    },
}

impl ToolContext {
    pub fn cwd(&self) -> &std::path::Path {
        if self.workspace.is_empty() {
            &self.session_dir
        } else {
            std::path::Path::new(&self.workspace)
        }
    }

    /// Local tools share a working directory. With Shell off, do not widen the
    /// selected roots via an absolute path, parent traversal or a symlink.
    pub fn resolve_path(
        &self,
        path: &str,
        allow_missing: bool,
    ) -> crate::Result<std::path::PathBuf> {
        use std::{
            fs,
            path::{Component, Path},
        };
        let invalid = crate::Error::Invalid("Use a path inside the session or selected workspace.");
        if path.is_empty() || path.contains('\0') || path.contains("://") {
            return Err(invalid);
        }
        let target = if path == "$SESSION" || path.starts_with("$SESSION/") {
            if !self.session_dir.is_absolute() {
                return Err(invalid);
            }
            self.session_dir.join(path[8..].trim_start_matches('/'))
        } else if path == "$WORKSPACE" || path.starts_with("$WORKSPACE/") {
            if self.workspace.is_empty() {
                return Err(invalid);
            }
            Path::new(&self.workspace).join(path[10..].trim_start_matches('/'))
        } else {
            self.cwd().join(path)
        };
        if !target.is_absolute() {
            return Err(invalid);
        }
        let error = |e| crate::Error::Tool(format!("Resolve {}: {e}", target.display()));
        if self.shell_enabled {
            if !allow_missing {
                fs::metadata(&target).map_err(error)?;
            }
            return Ok(target);
        }
        let base = [&self.session_dir as &Path, Path::new(&self.workspace)]
            .into_iter()
            .find(|base| base.is_absolute() && target.starts_with(base))
            .ok_or_else(|| invalid.clone())?;
        if !fs::symlink_metadata(base).map_err(error)?.is_dir() {
            return Err(invalid);
        }
        let mut current = base.to_owned();
        for part in target.strip_prefix(base).unwrap().components() {
            let Component::Normal(name) = part else {
                return Err(invalid);
            };
            current.push(name);
            match fs::symlink_metadata(&current) {
                Ok(m) if m.is_symlink() => return Err(invalid),
                Ok(_) => (),
                Err(e) if allow_missing && e.kind() == std::io::ErrorKind::NotFound => (),
                Err(e) => return Err(error(e)),
            }
        }
        Ok(current)
    }
    pub fn portable_path(&self, path: &std::path::Path) -> String {
        if self.session_dir.is_absolute()
            && let Ok(rel) = path.strip_prefix(&self.session_dir)
        {
            return format!("$SESSION/{}", rel.display());
        }
        path.display().to_string()
    }
}
