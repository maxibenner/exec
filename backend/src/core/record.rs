use super::*;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet, VecDeque};

/// Append-only runtime policy at a safe request boundary, not a UI message.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ToolAvailability {
    pub id: String,
    pub after_message_id: String,
    /// Sorted effective tool names, including both selection and capability checks.
    pub enabled: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ConversationRecord {
    pub version: u32,
    #[serde(default)]
    pub metadata: SessionMetadata,
    #[serde(default)]
    pub provider_state: Option<serde_json::Value>,
    #[serde(default)]
    pub usage: Option<TokenUsage>,
    #[serde(default)]
    pub resources: Vec<ResourceRef>,
    /// Cleared assets retain cleanup ownership without remaining usable attachments.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub cleanup_resources: Vec<ResourceRef>,
    #[serde(default)]
    pub configuration: Option<ConversationConfiguration>,
    pub id: String,
    pub model: String,
    #[serde(with = "nullable_workspace")]
    pub workspace: String,
    pub max_steps: usize,
    pub messages: Vec<Message>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tool_availability: Vec<ToolAvailability>,
    #[serde(default)]
    pub pending_input: Vec<Message>,
    #[serde(deserialize_with = "required_option")]
    pub operation: Option<Operation>,
    #[serde(rename = "executingToolID", deserialize_with = "required_option")]
    pub executing_tool_id: Option<String>,
}
// Keep the existing Rust string API. Only JSON null maps to the empty, non-path
// value; an empty path supplied as a string remains invalid.
pub(super) mod nullable_workspace {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    pub fn serialize<S: Serializer>(root: &str, serializer: S) -> Result<S::Ok, S::Error> {
        (!root.is_empty()).then_some(root).serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<String, D::Error> {
        match Option::<String>::deserialize(d)? {
            Some(path) if path.trim().is_empty() => {
                Err(serde::de::Error::custom("Invalid workspace"))
            }
            path => Ok(path.unwrap_or_default()),
        }
    }
}

// Nullable is not optional in the versioned disk schema. Missing fields indicate
// an incomplete record and must not silently become valid recovered state.
pub(crate) fn required_option<'de, T: Deserialize<'de>, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<Option<T>, D::Error> {
    Option::deserialize(deserializer)
}
impl ConversationRecord {
    /// Called only when preparing a model request, before its durable checkpoint.
    pub(super) fn update_tool_availability(&mut self, end: usize, enabled: Vec<String>) {
        if self
            .tool_availability
            .last()
            .is_some_and(|last| last.enabled == enabled)
        {
            return;
        }
        let after_message_id = self.messages[..end]
            .iter()
            .rev()
            .find(|m| m.in_context())
            .expect("model requests have history")
            .id()
            .to_owned();
        self.tool_availability.push(ToolAvailability {
            id: new_id(),
            after_message_id,
            enabled,
        });
        self.version = self.version.max(11);
    }

    /// Merge invisible runtime policy with transcript context, keeping IDs and image
    /// indices aligned. Anchors never split a tool-call/result batch.
    pub(super) fn provider_context(&self, end: usize) -> (Vec<ContextMessage>, Vec<String>) {
        let history = &self.messages[..end];
        let mut updates = self.tool_availability.iter().peekable();
        let mut messages = Vec::new();
        let mut ids = Vec::new();
        for (message, item) in history
            .iter()
            .filter(|m| m.in_context())
            .zip(context(history))
        {
            messages.push(item);
            ids.push(message.id().to_owned());
            while updates
                .peek()
                .is_some_and(|update| update.after_message_id == message.id())
            {
                let update = updates.next().unwrap();
                messages.push(ContextMessage::ToolAvailability {
                    enabled: update.enabled.clone(),
                });
                ids.push(update.id.clone());
            }
        }
        (messages, ids)
    }

    /// Count each managed image referenced by the transcript or pending input once.
    pub(crate) fn transcript_image_bytes(&self) -> u64 {
        let mut seen = HashSet::new();
        let mut bytes = 0u64;
        for message in self.messages.iter().chain(&self.pending_input) {
            let refs = match message {
                Message::Tool {
                    details:
                        Some(
                            ToolDetails::ShownImage { image }
                            | ToolDetails::FileInspection { image },
                        ),
                    ..
                } => std::slice::from_ref(image),
                _ => message.images(),
            };
            for image in refs {
                if seen.insert(&image.id) {
                    bytes = bytes.saturating_add(image.byte_count as u64);
                }
            }
        }
        bytes
    }

    /// Snapshot eligible image references, not another copy of the transcript.
    /// Adapters select the effective indices after projecting compacted context.
    pub(super) fn provider_images(&self, end: usize) -> HashMap<String, Vec<ImageRef>> {
        let inspection_enabled = self.metadata.tool_enabled("inspect_file");
        self.messages[..end]
            .iter()
            .filter_map(|m| {
                let refs = match m {
                    // Imported pixels are for display, not implicit retransmission.
                    Message::Tool {
                        details: Some(ToolDetails::Image { origin, .. }),
                        ..
                    } if origin == IMPORTED_IMAGE_ORIGIN => return None,
                    // A private inspection only supplies pixels at its own result while enabled.
                    Message::Tool {
                        outcome: ToolOutcome::Completed,
                        details: Some(ToolDetails::FileInspection { image }),
                        ..
                    } if inspection_enabled => std::slice::from_ref(image),
                    _ => m.images(),
                };
                (!refs.is_empty()).then(|| (m.id().to_owned(), refs.to_vec()))
            })
            .collect()
    }

    /// Build a request at a provider-visible boundary without modifying the record.
    pub(super) fn provider_request(
        &self,
        end: usize,
        tools: Vec<ToolDefinition>,
        has_catalog: bool,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> ProviderRequest {
        let config = self
            .configuration
            .as_ref()
            .expect("validated configuration");
        let (messages, message_ids) = self.provider_context(end);
        ProviderRequest {
            messages,
            message_ids,
            incomplete_message_ids: self.messages[..end]
                .iter()
                .filter(|m| m.is_incomplete_reply())
                .map(|m| m.id().to_owned())
                .collect(),
            images: Default::default(),
            audio: Default::default(),
            audio_admissions: Default::default(),
            provider_state: self.provider_state.clone(),
            model: self.model.clone(),
            instructions: config.instructions(&self.workspace, has_catalog),
            effort: config.settings.effort.clone(),
            tools,
            cancel: cancel.clone(),
        }
    }

    /// Any accepted input or operation permanently binds its workspace, including
    /// failed/interrupted turns and legacy records with frozen instructions.
    pub(crate) fn workspace_locked(&self) -> bool {
        self.configuration
            .as_ref()
            .is_some_and(|config| config.instructions_frozen)
            || !self.messages.is_empty()
            || !self.pending_input.is_empty()
            || self.operation.is_some()
    }

    /// Unsubmitted uploads may be read/attached by their owner. A reservation for a
    /// tool, however, only becomes public through its completed image result. This
    /// excludes private inspections, including ones interrupted before saving a result.
    pub(super) fn has_public_image(&self, id: &str) -> bool {
        let Some(resource) = self
            .resources
            .iter()
            .find(|r| r.kind == ResourceKind::Image && r.id == id)
        else {
            return false;
        };
        resource.call_id.is_empty() || self.messages.iter().any(|message| matches!(message,
            Message::Tool { call_id, outcome: ToolOutcome::Completed, details: Some(ToolDetails::Image { image, .. }), .. }
                if call_id == &resource.call_id && image.id == id))
    }

    /// A download needs both current ownership and an explicit display reference.
    /// Resource reservations, Markdown text and model-only pixels aren't publications.
    pub(super) fn downloadable_image(&self, id: &str) -> Option<&ImageRef> {
        if !self.has_public_image(id) {
            return None;
        }
        // Tool results follow their assistant batch in call order. Bind a result
        // to its call rather than trusting its image metadata alone.
        let mut batch = [].iter();
        for message in self.messages.iter().chain(&self.pending_input) {
            match message {
                Message::User { images, .. } => {
                    if let Some(image) = images.iter().find(|image| image.id == id) {
                        return Some(image);
                    }
                    batch = [].iter();
                }
                Message::Assistant { calls, .. } => batch = calls.iter(),
                Message::Tool {
                    call_id,
                    outcome,
                    details,
                    ..
                } => {
                    let Some(call) = batch.next() else { continue };
                    if call.id != *call_id || *outcome != ToolOutcome::Completed {
                        continue;
                    }
                    let image = match (call.name.as_str(), details) {
                        ("show_file", Some(ToolDetails::ShownImage { image })) => image,
                        ("generate_image", Some(ToolDetails::Image { image, origin }))
                            if origin == "generated" =>
                        {
                            image
                        }
                        _ => continue,
                    };
                    if image.id == id {
                        return Some(image);
                    }
                }
            }
        }
        None
    }

    pub fn validate(&self) -> Result<()> {
        self.metadata.validate()?;
        if self.usage.as_ref().is_some_and(|usage| !usage.valid()) {
            return Err(Error::Invalid("Invalid usage measurement."));
        }
        if self
            .provider_state
            .as_ref()
            .is_some_and(|state| !valid_provider_state(state))
        {
            return Err(Error::Invalid("Invalid provider state."));
        }
        let bad = Error::Invalid("Invalid or unsupported conversation record.");
        if !matches!(self.version, 1..=13)
            || (self.version < 12 && !self.cleanup_resources.is_empty())
            || (self.version < 11 && !self.tool_availability.is_empty())
            || self
                .metadata
                .parent
                .as_ref()
                .is_some_and(|p| self.version < 9 || p.session_id == self.id)
            || (self.version >= 2 && self.configuration.is_none())
            || (self.version == 1 && self.configuration.is_some())
            || !valid_id(&self.id)
            || self.model.trim().is_empty()
            || (!self.workspace.is_empty() && self.workspace.trim().is_empty())
            || self.max_steps == 0
            || self.max_steps > 9_007_199_254_740_991
        {
            return Err(bad);
        }
        if let Some(configuration) = &self.configuration {
            configuration.validate()?;
            if (self.workspace.is_empty() && configuration.workspace_instructions.is_some())
                || (!self.messages.is_empty() && !configuration.instructions_frozen)
            {
                return Err(bad);
            }
        }
        if self.operation.as_ref().is_some_and(|op| !valid_id(&op.id)) {
            return Err(bad);
        }
        let active = self.operation.as_ref().is_some_and(|o| o.state.active());
        // SessionFiles validates the write references and their reservations. Replay their
        // revisions in transcript order: a later edit must not authorize an earlier result.
        SessionFiles::from_record(self)?;
        let mut sources = FileResultSources::default();
        let mut ids = HashSet::new();
        let mut calls = HashMap::new();
        let mut pending = VecDeque::new();
        let mut availability = self.tool_availability.iter().peekable();
        for (index, message) in self.messages.iter().enumerate() {
            if !valid_id(message.id()) || !ids.insert(message.id()) {
                return Err(bad);
            }
            match message {
                Message::User {
                    images,
                    files,
                    audio,
                    text,
                    paste_ranges,
                    ..
                } => {
                    validate_paste_ranges(text, paste_ranges)?;
                    if (self.version < 13 && !audio.is_empty())
                        || (self.version < 8 && !files.is_empty())
                        || validate_message_files(files).is_err()
                        || (!audio.is_empty()
                            && input_media_budget(MediaBudget::default(), images, files, audio)
                                .is_err())
                        || files.iter().any(|f| {
                            !self.resources.iter().any(|r| {
                                r.id == f.id && r.kind == ResourceKind::File && r.call_id.is_empty()
                            })
                        })
                    {
                        return Err(bad);
                    }
                    if validate_message_images(images).is_err()
                        || images.iter().any(|i| {
                            !sources.images.contains_key(i.id.as_str())
                                && !self.resources.iter().any(|r| {
                                    r.id == i.id
                                        && r.kind == ResourceKind::Image
                                        && r.call_id.is_empty()
                                })
                        })
                    {
                        return Err(bad);
                    }
                    if !pending.is_empty() {
                        return Err(bad);
                    }
                }
                Message::Assistant {
                    calls: batch,
                    status,
                    ..
                } => {
                    if index == 0
                        || !pending.is_empty()
                        || batch.len() > 64
                        || (*status != MessageStatus::Completed
                            && !batch.is_empty()
                            && !(message.is_compaction() && *status == MessageStatus::Streaming))
                    {
                        return Err(bad);
                    }
                    if *status == MessageStatus::Streaming
                        && (index + 1 != self.messages.len() || !active)
                    {
                        return Err(bad);
                    }
                    for call in batch {
                        if call.id.trim().is_empty()
                            || call.name.trim().is_empty()
                            || calls.insert(call.id.as_str(), call).is_some()
                            || !valid_json_depth(
                                &serde_json::Value::Object(call.arguments.clone()),
                                0,
                            )
                        {
                            return Err(bad);
                        }
                        pending.push_back(call.id.as_str());
                    }
                }
                Message::Tool {
                    call_id,
                    outcome,
                    details,
                    ..
                } => {
                    let Some(&call) = calls.get(call_id.as_str()) else {
                        return Err(bad);
                    };
                    // Only publication calls give `sources` its manifest meaning. Failed
                    // attempts grant nothing; a live manifest needs a matching HTML result.
                    if *outcome == ToolOutcome::Completed
                        && matches!(call.name.as_str(), "show_file" | "show_html")
                        && !illustration_sources(call)?.is_empty()
                        && !matches!(details, Some(ToolDetails::Html { .. }))
                    {
                        return Err(bad);
                    }
                    if let Some(details) = details
                        && !sources.matches(call, details, message.text(), &self.resources)
                    {
                        return Err(bad);
                    }
                    if let Some(ToolDetails::Windows { windows }) = details {
                        let mut ids = HashSet::new();
                        if windows.len() > 256
                            || windows.iter().any(|w| {
                                w.id == 0
                                    || w.title.len() > 1024
                                    || w.title.contains('\0')
                                    || !ids.insert(w.id)
                            })
                        {
                            return Err(bad);
                        }
                    }
                    if let Some(ToolDetails::Image { image, origin }) = details {
                        if !["generated", "screenshot", IMPORTED_IMAGE_ORIGIN]
                            .contains(&origin.as_str())
                        {
                            return Err(bad);
                        }
                        image.validate()?;
                        if !self.resources.iter().any(|r| {
                            r.id == image.id
                                && r.kind == ResourceKind::Image
                                && r.call_id == *call_id
                        }) {
                            return Err(bad);
                        }
                    }
                    let delegation =
                        if let Some(ToolDetails::Delegation { total, results }) = details {
                            let mut children = HashSet::new();
                            if self.version < 10
                                || !(1..=8).contains(total)
                                || results.is_empty()
                                || results.len() > *total
                                || message.text().len() > MAX_DELEGATION_OUTPUT_BYTES
                                || results.iter().map(|r| r.text.len()).sum::<usize>()
                                    + 2 * (results.len() - 1)
                                    > DELEGATION_RESULT_BYTES
                                || results
                                    .windows(2)
                                    .any(|pair| pair[0].task_index >= pair[1].task_index)
                                || results.iter().any(|r| {
                                    r.task_index >= *total
                                        || !valid_id(&r.session_id)
                                        || !children.insert(&r.session_id)
                                        || !matches!(
                                            r.outcome,
                                            ToolOutcome::Completed
                                                | ToolOutcome::Failed
                                                | ToolOutcome::Interrupted
                                        )
                                })
                                || (*outcome == ToolOutcome::Completed && results.len() != *total)
                                || !self.messages.iter().any(|m| {
                                    matches!(m, Message::Assistant { calls, .. }
                                if calls.iter().any(|c| c.id == *call_id && c.name == "delegate"))
                                })
                            {
                                return Err(bad);
                            }
                            true
                        } else {
                            false
                        };
                    if details.is_some() && *outcome != ToolOutcome::Completed && !delegation {
                        return Err(bad);
                    }
                    if *outcome == ToolOutcome::Running {
                        if !delegation
                            || !active
                            || index + 1 != self.messages.len()
                            || self.executing_tool_id.as_ref() != Some(call_id)
                            || pending.front().copied() != Some(call_id.as_str())
                        {
                            return Err(bad);
                        }
                    } else if pending.pop_front() != Some(call_id.as_str()) {
                        return Err(bad);
                    }
                }
            }
            sources.observe(message);
            while availability
                .peek()
                .is_some_and(|update| update.after_message_id == message.id())
            {
                let update = availability.next().unwrap();
                if !message.in_context()
                    || !pending.is_empty()
                    || !valid_id(&update.id)
                    || !ids.insert(&update.id)
                    || update.enabled.iter().any(String::is_empty)
                    || update.enabled.windows(2).any(|pair| pair[0] >= pair[1])
                {
                    return Err(bad);
                }
            }
        }
        // Also rejects dangling/out-of-order anchors after restore or fork.
        if availability.next().is_some() {
            return Err(bad);
        }
        if (self.version < 3 && !self.pending_input.is_empty()) || self.pending_input.len() > 32 {
            return Err(bad);
        }
        for message in &self.pending_input {
            if !matches!(message, Message::User { text, images, files, audio, paste_ranges, .. }
                if validate_message_fields(text, images, files, audio, paste_ranges).is_ok()
                    && (self.version >= 13 || audio.is_empty())
                    && (self.version >= 8 || files.is_empty())
                    && files.iter().all(|f| self.resources.iter().any(|r| r.id == f.id && r.kind == ResourceKind::File && r.call_id.is_empty()))
                    && images.iter().all(|image| self.has_public_image(&image.id)))
                || !valid_id(message.id())
                || !ids.insert(message.id())
            {
                return Err(bad);
            }
        }
        validate_queued_media(self.pending_input.iter(), &[], &[], &[])?;
        let mut resources = HashSet::new();
        if self.resources.len() + self.cleanup_resources.len() > 4096
            || self
                .cleanup_resources
                .iter()
                .any(|r| !valid_id(&r.id) || !r.call_id.is_empty() || !resources.insert(&r.id))
            || self.resources.iter().any(|r| {
                !valid_id(&r.id)
                    || !(calls.contains_key(r.call_id.as_str())
                        || (matches!(r.kind, ResourceKind::Image | ResourceKind::File)
                            && r.call_id.is_empty()))
                    || !resources.insert(&r.id)
            })
        {
            return Err(bad);
        }
        if !self.pending_input.is_empty() && self.operation.is_none() {
            return Err(bad);
        }
        if !self.messages.is_empty()
            && (self.operation.is_none()
                || !matches!(self.messages.first(), Some(Message::User { .. })))
        {
            return Err(bad);
        }
        if !pending.is_empty() && !active {
            return Err(bad);
        }
        if let Some(id) = &self.executing_tool_id
            && (pending.front().copied() != Some(id.as_str())
                || !self.operation.as_ref().is_some_and(|o| {
                    matches!(
                        o.state,
                        OperationState::Running | OperationState::Cancelling
                    )
                }))
        {
            return Err(bad);
        }
        Ok(())
    }
    pub fn recover(mut self) -> Result<Self> {
        self.validate()?;
        if self.version == 1 {
            self.version = 2;
            self.configuration = Some(ConversationConfiguration::legacy());
        }
        self.version = self.version.max(9);
        if let Some(op) = &mut self.operation
            && op.state.active()
        {
            for message in &mut self.messages {
                let compaction = message.is_compaction();
                if let Message::Assistant { status, .. } = message
                    && *status == MessageStatus::Streaming
                {
                    *status = if compaction {
                        MessageStatus::Completed
                    } else {
                        MessageStatus::Interrupted
                    };
                }
            }
            finish_missing_results(&mut self.messages, self.executing_tool_id.as_deref());
            self.executing_tool_id = None;
            op.state = OperationState::Interrupted;
            op.error = Some(
                "Service restarted before the operation finished. No work was resumed.".into(),
            );
        }
        Ok(self)
    }
}
/// Authority available immediately before a result. In particular, reservations,
/// pending input, private previews and publications do not add selectable images.
#[derive(Default)]
struct FileResultSources<'a> {
    files: HashMap<&'a str, &'a str>,
    images: HashMap<&'a str, &'a ImageRef>,
}
impl<'a> FileResultSources<'a> {
    fn observe(&mut self, message: &'a Message) {
        if let Message::Tool {
            outcome: ToolOutcome::Completed,
            details:
                Some(ToolDetails::SessionFile { file } | ToolDetails::HtmlDraft { draft: file }),
            ..
        } = message
        {
            self.files.insert(&file.name, &file.revision);
        }
        for image in message.images() {
            self.images.entry(&image.id).or_insert(image);
        }
    }

    fn matches(
        &self,
        call: &ToolCall,
        details: &ToolDetails,
        text: &str,
        resources: &[ResourceRef],
    ) -> bool {
        let arg = |key| call.arguments.get(key).and_then(serde_json::Value::as_str);
        let mut reserved = resources.iter().filter(|r| r.call_id == call.id);
        if call.name == ILLUSTRATION_TOOL_NAME {
            // SessionFiles binds the path and reservation. A whole-document writer
            // also lets us verify both sides of the revision change on restore.
            let ToolDetails::SessionFile { file } = details else {
                return false;
            };
            return only_args(call, &["path", "expected_revision", "html"])
                && arg("expected_revision")
                    == Some(self.files.get(file.name.as_str()).copied().unwrap_or("new"))
                && arg("html").is_some_and(|html| source_matches_revision(html, &file.revision));
        }
        let legacy = call.name == "show_html";
        let path = arg(if legacy { "name" } else { "path" });
        let revision = arg("revision");
        let current_file = || {
            path.and_then(|p| self.files.get(p).copied())
                .is_some_and(|r| Some(r) == revision)
        };
        let existing_image = |image: &ImageRef| {
            path.and_then(|p| p.strip_prefix("asset:")) == Some(image.id.as_str())
                && revision == Some(image.sha256.as_str())
                && valid_session_file_revision(&image.sha256)
                && self.images.get(image.id.as_str()).copied() == Some(image)
        };
        match details {
            ToolDetails::Html {
                version,
                name,
                revision: digest,
                source,
            }
            | ToolDetails::Svg {
                version,
                name,
                revision: digest,
                source,
            } => {
                let html = matches!(details, ToolDetails::Html { .. });
                ((html && legacy) || call.name == "show_file")
                    && valid_show_args(call, text, legacy)
                    && *version == 1
                    && valid_session_file_name(name)
                    && name.ends_with(if html { ".html" } else { ".svg" })
                    && path == Some(name)
                    && revision == Some(digest)
                    && current_file()
                    && source_matches_revision(source, digest)
                    && reserved.next().is_none()
            }
            ToolDetails::ShownImage { image } => {
                call.name == "show_file"
                    && valid_show_args(call, text, false)
                    && existing_image(image)
                    && reserved.next().is_none()
            }
            ToolDetails::FileInspection { image } => {
                let Some(width) = integer_or_default(call, "width", 240..=1440, Some(640)) else {
                    return false;
                };
                let Some(height) = integer_or_default(call, "height", 180..=2160, Some(360)) else {
                    return false;
                };
                if call.name != "inspect_file"
                    || !only_args(call, &["path", "revision", "width", "height"])
                {
                    return false;
                }
                if path.is_some_and(|p| p.starts_with("asset:")) {
                    existing_image(image) && reserved.next().is_none()
                } else {
                    current_file()
                        && path.is_some_and(|p| p.ends_with(".html") || p.ends_with(".svg"))
                        && image.validate().is_ok()
                        && image.media_type == "image/png"
                        && u64::from(image.width) == width
                        && u64::from(image.height) == height
                        && image.byte_count <= 3 * 1024 * 1024
                        && reserved
                            .next()
                            .is_some_and(|r| r.kind == ResourceKind::Image && r.id == image.id)
                        && reserved.next().is_none()
                }
            }
            // In particular a preview may not be relabelled as a generated image.
            _ => !matches!(
                call.name.as_str(),
                "show_file" | "show_html" | "inspect_file"
            ),
        }
    }
}

fn source_matches_revision(source: &str, digest: &str) -> bool {
    source.len() <= MAX_SESSION_FILE_BYTES
        && !source.trim().is_empty()
        && !source.contains('\0')
        && format!("{:x}", Sha256::digest(source.as_bytes())) == digest
}

fn only_args(call: &ToolCall, keys: &[&str]) -> bool {
    call.arguments
        .keys()
        .all(|key| keys.contains(&key.as_str()))
}

fn integer_or_default(
    call: &ToolCall,
    key: &str,
    range: std::ops::RangeInclusive<u64>,
    default: Option<u64>,
) -> Option<u64> {
    match call.arguments.get(key) {
        None | Some(serde_json::Value::Null) => default,
        Some(v) => v.as_u64().filter(|n| range.contains(n)),
    }
}

fn valid_show_args(call: &ToolCall, text: &str, legacy: bool) -> bool {
    let arg = |key| call.arguments.get(key).and_then(serde_json::Value::as_str);
    let Some(title) = arg("title") else {
        return false;
    };
    let keys: &[_] = if legacy {
        &["name", "revision", "title", "summary", "preferred_height"]
    } else {
        &[
            "path",
            "revision",
            "title",
            "summary",
            "preferred_height",
            "sources",
        ]
    };
    only_args(call, keys)
        && arg("summary") == Some(text)
        && !text.trim().is_empty()
        && text.len() <= 2048
        && !text.contains('\0')
        && !title.trim().is_empty()
        && title.len() <= 160
        && !title
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
        && integer_or_default(
            call,
            "preferred_height",
            180..=520,
            (!legacy).then_some(320),
        )
        .is_some()
}

pub(super) fn valid_provider_state(state: &serde_json::Value) -> bool {
    valid_json_depth(state, 0)
        && serde_json::to_vec(state).is_ok_and(|bytes| bytes.len() <= 8 * 1024 * 1024)
}

pub fn valid_json_depth(value: &serde_json::Value, depth: usize) -> bool {
    depth <= 64
        && match value {
            serde_json::Value::Array(a) => a.iter().all(|v| valid_json_depth(v, depth + 1)),
            serde_json::Value::Object(a) => a.values().all(|v| valid_json_depth(v, depth + 1)),
            _ => true,
        }
}
pub fn finish_missing_results(messages: &mut Vec<Message>, intent: Option<&str>) {
    for message in messages.iter_mut() {
        if let Message::Tool { text, outcome, .. } = message
            && *outcome == ToolOutcome::Running
        {
            *outcome = ToolOutcome::Interrupted;
            append_delegation_notice(
                text,
                "Delegation interrupted before all results were returned.",
            );
        }
    }
    let results: HashSet<_> = messages
        .iter()
        .filter_map(|m| {
            if let Message::Tool { call_id, .. } = m {
                Some(call_id.clone())
            } else {
                None
            }
        })
        .collect();
    let missing: Vec<_> = messages
        .iter()
        .flat_map(|m| match m {
            Message::Assistant {
                calls,
                status: MessageStatus::Completed,
                ..
            } => calls.as_slice(),
            _ => &[],
        })
        .filter(|c| !results.contains(&c.id))
        .map(|c| c.id.clone())
        .collect();
    for call_id in missing {
        let uncertain = intent == Some(call_id.as_str());
        messages.push(Message::Tool{id:new_id(),call_id,details:None,text: if uncertain {
            "Execution was interrupted before a durable result was recorded; it may have had effects."
        } else { "Not executed: operation interrupted before this action started." }.into(),
            outcome:if uncertain {ToolOutcome::Interrupted} else {ToolOutcome::NotExecuted}});
    }
}

#[cfg(test)]
mod file_result_tests {
    use super::*;
    use serde_json::{Value, json};

    fn result_record(tool: &str, args: Value, details: Value) -> Value {
        json!({
            "version":12,"id":new_id(),"model":"test","workspace":"/test","maxSteps":4,
            "configuration":ConversationConfiguration::legacy(),
            "operation":{"id":new_id(),"state":"completed"},"executingToolID":null,
            "resources":[],"messages":[
                {"role":"user","id":new_id(),"text":"test"},
                {"role":"assistant","id":new_id(),"text":"","status":"completed",
                 "calls":[{"id":"result","name":tool,"arguments":args}]},
                {"role":"tool","id":new_id(),"callID":"result","text":"Result","outcome":"completed","details":details}
            ]
        })
    }
    fn parse(value: &Value) -> ConversationRecord {
        serde_json::from_value(value.clone()).unwrap()
    }
    fn image() -> Value {
        json!({"id":new_id(),"name":"test","width":640,"height":360,"mediaType":"image/png",
            "byteCount":1024,"sha256":"b".repeat(64)})
    }
    fn rejects(record: &Value, pointer: &str, change: Value) {
        let mut forged = record.clone();
        *forged.pointer_mut(pointer).unwrap() = change;
        assert!(
            parse(&forged).validate().is_err(),
            "accepted change at {pointer}"
        );
    }

    #[test]
    fn asset_results_require_the_exact_previously_consumed_reference_without_a_reservation() {
        let image = image();
        let path = format!("asset:{}", image["id"].as_str().unwrap());
        for (tool, kind) in [
            ("show_file", "shown_image"),
            ("inspect_file", "file_inspection"),
        ] {
            let mut args = json!({"path":path,"revision":image["sha256"]});
            if tool == "show_file" {
                args["title"] = json!("Chart");
                args["summary"] = json!("Result");
            }
            let details = json!({"type":kind,"image":image});
            let mut record = result_record(tool, args, details.clone());
            record["resources"] = json!([{"id":image["id"],"kind":"image","callID":""}]);
            record["messages"][0]["images"] = json!([image]);
            let valid = parse(&record).recover().unwrap();
            assert_eq!(
                serde_json::to_value(&valid.messages[2]).unwrap()["details"],
                details
            );
            assert!(valid.messages[2].images().is_empty());
            rejects(&record, "/messages/1/calls/0/name", json!("read_file"));
            rejects(
                &record,
                "/messages/1/calls/0/arguments/path",
                json!("plot.png"),
            );
            rejects(
                &record,
                "/messages/1/calls/0/arguments/revision",
                json!("a".repeat(64)),
            );
            rejects(
                &record,
                "/messages/2/details/image/name",
                json!("metadata substitution"),
            );
            rejects(&record, "/messages/2/outcome", json!("failed"));
            rejects(&record, "/resources", json!([])); // not owned
            rejects(&record, "/messages/0/images", json!([])); // owned but not consumed
            let mut reserved = record["resources"].clone();
            reserved
                .as_array_mut()
                .unwrap()
                .push(json!({"id":new_id(),"kind":"image","callID":"result"}));
            rejects(&record, "/resources", reserved);
        }
    }

    #[test]
    fn inspecting_a_capture_does_not_publish_it_but_showing_it_does() {
        let image = image();
        let id = image["id"].as_str().unwrap();
        let mut capture = result_record(
            "take_screenshot",
            json!({"target":"desktop"}),
            json!({"type":"image","origin":"screenshot","image":image}),
        );
        capture["resources"] = json!([{"id":id,"kind":"image","callID":"result"}]);
        for (tool, kind) in [
            ("inspect_file", "file_inspection"),
            ("show_file", "shown_image"),
        ] {
            let mut args = json!({"path":format!("asset:{id}"), "revision":image["sha256"]});
            if tool == "show_file" {
                args["title"] = json!("Chart");
                args["summary"] = json!("Result");
            }
            let mut next = result_record(tool, args, json!({"type":kind,"image":image}));
            next["messages"][1]["calls"][0]["id"] = json!("next");
            next["messages"][2]["callID"] = json!("next");
            let mut record = capture.clone();
            record["messages"]
                .as_array_mut()
                .unwrap()
                .extend_from_slice(&next["messages"].as_array().unwrap()[1..]);
            let record = parse(&record).recover().unwrap();
            assert_eq!(record.downloadable_image(id).is_some(), tool == "show_file");
        }
    }

    fn insert_session_edit(record: &mut Value, path: &str, revision: &str) {
        let file_id = new_id();
        record["resources"]
            .as_array_mut()
            .unwrap()
            .insert(0, json!({"id":file_id,"kind":"file","callID":"edit"}));
        record["messages"].as_array_mut().unwrap().splice(1..1, [
            json!({"role":"assistant","id":new_id(),"text":"","status":"completed","calls":[{
                "id":"edit","name":"edit_file","arguments":{"scope":"session","path":path}}]}),
            json!({"role":"tool","id":new_id(),"callID":"edit","text":"Saved","outcome":"completed",
                "details":{"type":"session_file","name":path,"fileId":file_id,"revision":revision}})
        ]);
    }

    #[test]
    fn publication_is_bound_to_the_source_owned_at_publication_time() {
        let path = "chart.svg";
        let source = "<svg/>";
        let revision = format!("{:x}", Sha256::digest(source));
        let mut record = result_record(
            "show_file",
            json!({"path":path,"revision":revision,"title":"Chart","summary":"Result","preferred_height":null}),
            json!({"type":"svg","version":1,"name":path,"revision":revision,"source":source}),
        );
        insert_session_edit(&mut record, path, &revision);
        parse(&record).recover().unwrap();
        rejects(&record, "/messages/4/details/type", json!("html"));
        rejects(
            &record,
            "/messages/4/details/source",
            json!("<svg>substituted</svg>"),
        );
        rejects(&record, "/messages/4/text", json!("not the summary"));
        rejects(
            &record,
            "/messages/3/calls/0/arguments/preferred_height",
            json!(10000),
        );
        // Same ledger and valid final version, but the edit happened *after* show.
        record["messages"].as_array_mut().unwrap()[1..].rotate_left(2);
        assert!(parse(&record).validate().is_err());
    }

    #[test]
    fn custom_tools_can_restore_their_own_sources_argument() {
        let record = result_record("custom_tool", json!({"sources":"archive"}), Value::Null);
        parse(&record).recover().unwrap();
    }

    #[test]
    fn live_sources_survive_restore_only_on_a_matching_html_publication() {
        let manifest = json!([{"name":"series","kind":"text","source":"data/latest.csv"}]);
        let source = "<p>Offline chart</p>";
        let revision = crate::tools::revision(source.as_bytes());
        for (tool, path, path_key, kind) in [
            ("show_file", "chart.html", "path", "html"),
            ("show_file", "chart.svg", "path", "svg"),
            ("show_html", "chart.html", "name", "html"),
        ] {
            let args = json!({path_key:path, "revision":revision, "title":"Chart", "summary":"Result", "preferred_height":240});
            let details =
                json!({"type":kind,"version":1,"name":path,"revision":revision,"source":source});
            let mut record = result_record(tool, args, details);
            insert_session_edit(&mut record, path, &revision);
            parse(&record).recover().unwrap(); // Historical record with no sources field.
            for empty in [Value::Null, json!([])] {
                record["messages"][3]["calls"][0]["arguments"]["sources"] = empty;
                assert_eq!(parse(&record).validate().is_ok(), tool == "show_file");
            }
            record["messages"][3]["calls"][0]["arguments"]["sources"] = manifest.clone();
            if tool != "show_file" || kind != "html" {
                assert!(parse(&record).validate().is_err());
                continue;
            }
            let restored = parse(&record).recover().unwrap();
            assert_eq!(
                serde_json::to_value(restored.messages).unwrap()[3],
                record["messages"][3]
            );
            rejects(
                &record,
                "/messages/3/calls/0/arguments/sources/0/source",
                json!("../private"),
            );
            rejects(&record, "/messages/4/details", Value::Null);
            rejects(
                &record,
                "/messages/4/details/revision",
                json!("a".repeat(64)),
            );
            // An unrelated tool cannot publish HTML, even with matching arguments.
            rejects(&record, "/messages/3/calls/0/name", json!("custom_tool"));
        }
        // Bad provider inputs remain recoverable as failed calls, not successful grants.
        let mut failed = result_record(
            "show_file",
            json!({"path":"chart.html","sources":"malformed"}),
            Value::Null,
        );
        failed["messages"][2]["outcome"] = json!("failed");
        parse(&failed).recover().unwrap();
    }

    #[test]
    fn rendered_preview_requires_current_source_and_its_own_private_reservation() {
        let image = image();
        let path = "chart.svg";
        let revision = "a".repeat(64);
        let mut record = result_record(
            "inspect_file",
            json!({"path":path,"revision":revision}),
            json!({"type":"file_inspection","image":image}),
        );
        record["resources"] = json!([{ "id":image["id"],"kind":"image","callID":"result" }]);
        insert_session_edit(&mut record, path, &revision);
        let valid = parse(&record).recover().unwrap();
        assert!(!valid.has_public_image(image["id"].as_str().unwrap()));
        assert!(valid.messages.iter().all(|m| m.images().is_empty()));
        // A crash between reserving/storing pixels and saving the result leaves
        // cleanup ownership, not a readable upload or an inspected image to replay.
        let mut crash = record.clone();
        crash["messages"].as_array_mut().unwrap().pop();
        crash["operation"]["state"] = json!("running");
        crash["executingToolID"] = json!("result");
        let recovered = parse(&crash).recover().unwrap();
        recovered.validate().unwrap();
        assert_eq!(recovered.resources, valid.resources);
        assert!(!recovered.has_public_image(image["id"].as_str().unwrap()));
        assert!(matches!(
            recovered.messages.last(),
            Some(Message::Tool {
                outcome: ToolOutcome::Interrupted,
                details: None,
                ..
            })
        ));

        rejects(
            &record,
            "/messages/3/calls/0/arguments/path",
            json!("other.svg"),
        );
        rejects(
            &record,
            "/messages/3/calls/0/arguments/revision",
            json!("b".repeat(64)),
        );
        rejects(&record, "/resources/1/callID", json!("edit"));
        rejects(&record, "/messages/4/details/image/id", json!(new_id()));
        rejects(&record, "/messages/4/details/image/width", json!(641));
        let mut tall = record.clone();
        tall["messages"][3]["calls"][0]["arguments"]["height"] = json!(2160);
        assert!(parse(&tall).validate().is_err());
        tall["messages"][4]["details"]["image"]["height"] = json!(2160);
        parse(&tall).recover().unwrap();
        tall["messages"][3]["calls"][0]["arguments"]["height"] = json!(2161);
        tall["messages"][4]["details"]["image"]["height"] = json!(2161);
        assert!(parse(&tall).validate().is_err());
        rejects(
            &record,
            "/messages/4/details/image/byteCount",
            json!(3 * 1024 * 1024 + 1),
        );
        rejects(
            &record,
            "/messages/4/details",
            json!({"type":"image","image":image,"origin":"generated"}),
        );
        let attachment = json!({"role":"user","id":new_id(),"text":"","images":[image]});
        record["pendingInput"] = json!([attachment]);
        assert!(parse(&record).validate().is_err());
        record["pendingInput"] = json!([]);
        record["messages"].as_array_mut().unwrap().push(attachment);
        assert!(parse(&record).validate().is_err());
    }
}
