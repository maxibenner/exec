//! Private read-only dispatch. Never enter the parent's operation/approval machinery.
use super::*;

// Positive list: visual tools can capture, create resources, or publish live sources;
// an unknown executor must not acquire popup authority just by joining the catalog.
fn research_tool(name: &str) -> bool {
    matches!(
        name,
        "list_files" | "read_file" | "search_text" | "web_search" | "fetch_content"
    )
}

impl Conversation {
    pub(super) fn research_tools(
        &self,
        record: &ConversationRecord,
        context: &ToolContext,
    ) -> Vec<ToolDefinition> {
        self.definitions
            .iter()
            .filter(|d| {
                research_tool(&d.name)
                    && !record.metadata.asks(&d.name)
                    && self.tool_enabled(record, &d.name, context)
            })
            .map(|d| self.tool_definition(d, context))
            .collect()
    }

    pub(super) async fn research_call(
        &self,
        call: &ToolCall,
        context: &ToolContext,
        session: &CancellationToken,
    ) -> Result<String> {
        let mut context = context.clone();
        context.call_id = call.id.clone();
        let authorize = || {
            let state = self.state();
            check_cancel(session)?;
            check_cancel(&context.cancel)?;
            if !research_tool(&call.name)
                || state.record.metadata.asks(&call.name)
                || !self.tool_enabled(&state.record, &call.name, &context)
            {
                return Err(Error::Invalid("Investigation tool is unavailable."));
            }
            Ok(())
        };
        authorize()?;
        let prepared = self.tools[&call.name]
            .prepare(call.arguments.clone(), context.clone())
            .await?;
        // Even in Auto mode the popup cannot obtain consent or checkpoint resources.
        if prepared.approval().is_some() || !prepared.resources().is_empty() {
            return Err(Error::Invalid(
                "Investigation requires a read-only tool without approval.",
            ));
        }
        authorize()?;
        let text = prepared.execute().await?;
        if text.len() > 256 * 1024 || text.contains('\0') {
            return Err(Error::Invalid("Invalid investigation tool result."));
        }
        Ok(text)
    }
}

/// Stage a complete decision before preparing even the first tool. Reject calls
/// outside this exact request's schemas (including a mixed valid/invalid batch).
pub(super) async fn decision(
    provider: &dyn ChatProvider,
    send: ProviderRequest,
    request: &mut ProviderRequest,
    known: &mut HashSet<String>,
) -> Result<(String, Vec<ToolCall>)> {
    let mut stream = provider.stream(send);
    let mut text = String::new();
    let mut calls = Vec::new();
    let mut metadata = None;
    for _ in 0..65_536 {
        tokio::task::consume_budget().await;
        match stream
            .next()
            .await
            .transpose()?
            .ok_or(Error::Provider(ProviderFailure::StreamEnded))?
        {
            ProviderEvent::Text(delta)
                if delta.len() <= MAX_ANSWER - text.len() && !delta.contains('\0') =>
            {
                text.push_str(&delta)
            }
            ProviderEvent::TextSnapshot(value)
                if value.len() <= MAX_ANSWER && !value.contains('\0') =>
            {
                text = value
            }
            ProviderEvent::ResponseGap | ProviderEvent::ToolArgumentActivity => {}
            ProviderEvent::Metadata { state, .. }
                if metadata.is_none() && state.as_ref().is_none_or(valid_provider_state) =>
            {
                metadata = Some(state)
            }
            ProviderEvent::ToolCall(call)
                if calls.len() < MAX_BATCH_CALLS
                    && request.tools.iter().any(|d| d.name == call.name)
                    && !call.id.trim().is_empty()
                    && call.id.len() <= 512
                    && !call.id.starts_with("compaction:")
                    && serde_json::to_vec(&call.arguments)?.len() <= 16 * 1024
                    && known.insert(call.id.clone()) =>
            {
                calls.push(call)
            }
            end @ (ProviderEvent::Done | ProviderEvent::Continue)
                if !calls.is_empty() || (end == ProviderEvent::Done && !text.trim().is_empty()) =>
            {
                if let Some(state) = metadata {
                    request.provider_state = state;
                }
                return Ok((text, calls));
            }
            _ => break,
        }
    }
    Err(Error::Provider(ProviderFailure::MalformedResponse))
}
