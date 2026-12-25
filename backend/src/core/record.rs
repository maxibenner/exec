use super::*;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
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
    /// Only unsubmitted upload receipts. Consumed paths live in their message.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub uploads: Vec<FileRef>,
    #[serde(default)]
    pub configuration: Option<ConversationConfiguration>,
    pub id: String,
    pub model: String,
    #[serde(with = "nullable_workspace")]
    pub workspace: String,
    pub max_steps: usize,
    /// A caller-specified per-turn budget, independent of the runtime default on restore.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decision_budget: Option<std::num::NonZeroUsize>,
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
    /// Replay existing policy rows without changing historical IDs or image indices.
    /// New requests communicate availability through their schemas alone.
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

    /// Snapshot eligible image references, not another copy of the transcript.
    /// Adapters select the effective indices after projecting compacted context.
    pub(super) fn provider_images(&self, end: usize) -> HashMap<String, Vec<ImageRef>> {
        self.messages[..end]
            .iter()
            .filter_map(|m| {
                let refs = match m {
                    // Imported pixels are for display, not implicit retransmission.
                    Message::Tool {
                        details: Some(ToolDetails::Image { origin, .. }),
                        ..
                    } if origin == IMPORTED_IMAGE_ORIGIN => return None,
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
        session: &std::path::Path,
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
            instructions: config.instructions(&self.workspace, session),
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
            || validate_message_files(&self.uploads).is_err()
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
        let mut consumed_images = HashSet::new();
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
                    {
                        return Err(bad);
                    }
                    if validate_message_images(images).is_err()
                        || images.iter().any(|i| {
                            !consumed_images.contains(i.id.as_str())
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
                    if let Some(ToolDetails::Site { path, root, .. }) = details {
                        if call.name != "show_file"
                            || call
                                .arguments
                                .get("mode")
                                .is_some_and(|mode| mode != "show")
                            || *outcome != ToolOutcome::Completed
                            || path.is_empty()
                            || path.contains('\0')
                        {
                            return Err(bad);
                        }
                        match root {
                            Some(dir)
                                if !dir.is_empty()
                                    && std::path::Path::new(path).starts_with(dir)
                                    && !std::path::Path::new(path)
                                        .components()
                                        .any(|p| p == std::path::Component::ParentDir) => {}
                            None if reqwest::Url::parse(path).is_ok_and(|url| {
                                matches!(url.scheme(), "http" | "https")
                                    && url.username().is_empty()
                                    && url.password().is_none()
                            }) => {}
                            _ => return Err(bad),
                        }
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
            consumed_images.extend(message.images().iter().map(|image| image.id.as_str()));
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
                    && images.iter().all(|image| self.has_public_image(&image.id)))
                || !valid_id(message.id())
                || !ids.insert(message.id())
            {
                return Err(bad);
            }
        }
        validate_queued_media(self.pending_input.iter(), &[], &[], &[])?;
        let mut resources = HashSet::new();
        if self.resources.iter().any(|r| {
            !valid_id(&r.id)
                || !(calls.contains_key(r.call_id.as_str())
                    || (matches!(r.kind, ResourceKind::Image | ResourceKind::File)
                        && r.call_id.is_empty()))
                || !resources.insert(&r.id)
        }) {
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
