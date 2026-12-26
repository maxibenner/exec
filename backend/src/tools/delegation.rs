mod attachments;
use super::*;
use crate::{check_cancel, manager::AgentManager};
use std::{fs, io::Write, os::unix::fs::OpenOptionsExt, sync::Weak};

async fn run_child(
    child: &Arc<Conversation>,
    task: Task,
    manager: &Arc<AgentManager>,
    instructions: Option<String>,
    context: &ToolContext,
) -> Result<String> {
    let cancel = &context.cancel;
    check_cancel(cancel)?;
    let files = attachments::send(
        manager,
        &child.id,
        &context.session_dir,
        task.attachments,
        cancel,
    )
    .await?;
    check_cancel(cancel)?;
    // The child is visible before submission. Never apply the parent's task
    // and guide to a workspace selected in the meantime.
    let mut submission = child.submit_attachments_with_naming(
        UserInput::new(task.text, vec![], files),
        instructions,
        false,
        Some(&context.workspace),
        None,
    )?;
    let operation = tokio::select! { biased;
        _ = cancel.cancelled() => {
            child.cancel(&submission.operation_id);
            // Keep owning the child until its tools have finished cleanup, and
            // preserve its actual result if completion won the cancellation race.
            submission.completion.await.map_err(|_| Error::Internal)?
        }
        result = &mut submission.completion => result.map_err(|_| Error::Internal)?,
    };
    if operation.state != OperationState::Completed {
        return Err(failure(format!(
            "Sub-agent session {} {}. It may have had effects.{}",
            child.id,
            if operation.state == OperationState::Interrupted {
                "was cancelled by user"
            } else {
                "failed"
            },
            operation
                .error
                .map_or_else(String::new, |error| format!("\n{error}"))
        )));
    }
    // Only successful operation settlement establishes finality. Never search
    // backward for a tool-free progress message if the terminal reply is missing.
    match child.snapshot().messages.pop() {
        Some(Message::Assistant {
            text,
            calls,
            status: MessageStatus::Completed,
            ..
        }) if calls.is_empty() => Ok(text),
        _ => Err(Error::Internal),
    }
}

// The parent checkpoint contains a preview, not the only copy of the answer.
// A failed write must leave the child intact, just like a failed checkpoint.
async fn save_result(
    context: &ToolContext,
    child_id: &str,
    answer: String,
    heading: String,
    limit: usize,
) -> Result<String> {
    let path = context.resolve_path(&format!("$SESSION/delegates/{child_id}.txt"), true)?;
    let name = context.portable_path(&path);
    blocking(move || {
        let write = || -> std::io::Result<()> {
            let dir = path.parent().unwrap();
            fs::create_dir_all(dir)?;
            if !dir.symlink_metadata()?.is_dir() {
                return Err(std::io::Error::other(
                    "Expected a session directory, not a link",
                ));
            }
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)?;
            file.write_all(answer.as_bytes())?;
            file.sync_all()
        };
        write().map_err(|e| failure(format!("Save delegate result {name}: {e}")))?;
        let mut text = format!("{heading}Full result: {name}\n\n");
        let room = limit.saturating_sub(text.len()).min(4096);
        if answer.len() <= room {
            text.push_str(&answer);
        } else {
            const MARKER: &str = "\n[Response truncated; see full result above.]";
            text.push_str(&answer[..answer.floor_char_boundary(room.saturating_sub(MARKER.len()))]);
            text.push_str(MARKER);
        }
        Ok(text)
    })
    .await
}

struct Delegate {
    manager: Weak<AgentManager>,
    provider: Arc<dyn ChatProvider>,
    tools: Vec<Arc<dyn Tool>>,
}
pub(crate) fn create_delegate_tool(
    manager: &Arc<AgentManager>,
    provider: Arc<dyn ChatProvider>,
    tools: Vec<Arc<dyn Tool>>,
) -> Arc<dyn Tool> {
    Arc::new(Delegate {
        manager: Arc::downgrade(manager),
        provider,
        tools,
    })
}
#[async_trait]
impl Tool for Delegate {
    fn definition(&self) -> ToolDefinition {
        let attachments = serde_json::json!({"type":"array","maxItems":MAX_MESSAGE_FILES,"items":{"type":"string"},"description":"Optional parent $SESSION/ file paths copied to this child only (32 MiB total)."});
        let parameters = schema(
            serde_json::json!({
            "task": {"type": "string"},
            "title": title_schema(),
            "attachments": attachments,
            "tasks": {
                "type": "array", "minItems": 1, "maxItems": 8,
                "items": {
                    "type": "object",
                    "properties": {"task": {"type": "string"}, "title": title_schema(), "attachments": attachments},
                    "required": ["task", "title"],
                    "additionalProperties": false
                }
            }
            }),
            &[],
        );
        ToolDefinition {
            name: "delegate".into(),
            description: "Delegate one task with a title, or independent {task, title} pairs in tasks (up to eight children per turn). Children share the workspace, model, instructions and approval policy, not the transcript or session directory. Supply necessary context and avoid conflicting edits. Children cannot delegate, generate images or capture screenshots. Returns ordered excerpts, full result paths and copies of files placed directly in each successful child’s $SESSION/outbox/ (up to four files, 32 MiB per child). Child sessions are deleted after saving. Cancellation stops children and waits for cleanup. A failed child does not cancel siblings. Do not retry failed or interrupted delegation without a new user request.".into(),
            parameters,
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(&args, &["task", "title", "tasks", "attachments"])?;
        let tasks = match (args.get("task"), args.get("tasks")) {
            (Some(_), None) => vec![parse_task(&args)?],
            (None, Some(value))
                if !args.contains_key("title") && !args.contains_key("attachments") =>
            {
                let values = value
                    .as_array()
                    .ok_or_else(|| failure("tasks must be an array."))?;
                if values.is_empty() || values.len() > 8 {
                    return Err(failure("Delegation requires one to eight tasks."));
                }
                values
                    .iter()
                    .map(|value| {
                        let task = value.as_object().ok_or_else(|| {
                            failure("Each task must be an object with task and title.")
                        })?;
                        fields(task, &["task", "title", "attachments"])?;
                        parse_task(task)
                    })
                    .collect::<Result<Vec<_>>>()?
            }
            _ => return Err(failure("Supply exactly one of task or tasks.")),
        };
        let (tasks, titles): (Vec<_>, Vec<_>) = tasks.into_iter().unzip();
        let manager = self.manager.upgrade().ok_or(Error::Internal)?;
        let parent = manager.get(&context.conversation_id)?;
        if parent.parent().is_some() {
            return Err(failure("Sub-agents cannot delegate."));
        }
        let provider = self.provider.clone();
        let tools = self.tools.clone();
        Ok(Box::new(Action {
            resources: vec![],
            details: None,
            approval: None,
            execute: Box::new(move || {
                Box::pin(async move {
                    let total = tasks.len();
                    let children = manager
                        .create_children(&context, &titles, provider, tools)
                        .await?;
                    let limit = (DELEGATION_RESULT_BYTES - 2 * (total - 1)) / total;
                    // Each future owns execution, checkpoint and cleanup. join_all polls
                    // them concurrently but retains every sibling even if one fails.
                    let executions = children.into_iter().zip(tasks).enumerate().map(
                        |(index, ((child, instructions), task))| {
                            let manager = &manager;
                            let parent = &parent;
                            let context = &context;
                            async move {
                                let mut heading = if total == 1 {
                                    String::new()
                                } else {
                                    format!("Task {}\n", index + 1)
                                };
                                let result = run_child(&child, task, manager, instructions, context).await;
                                if result.is_ok() {
                                    // Like a failed text checkpoint, a failed export must retain the child.
                                    let files = attachments::collect(manager, &parent.id, child.session_dir()).await?;
                                    if !files.is_empty() {
                                        let paths: Vec<_> = files.iter().map(|f| &f.path).collect();
                                        heading.push_str(&format!("Attachments: {}\n", serde_json::json!(paths)));
                                    }
                                }
                                // Cancellation still checkpoints the child result before deletion.
                                let outcome = if result.is_ok() {
                                    ToolOutcome::Completed
                                } else if matches!(result, Err(Error::Cancelled))
                                    || child.snapshot().operation.is_some_and(|op| {
                                        op.state == OperationState::Interrupted
                                    })
                                {
                                    ToolOutcome::Interrupted
                                } else {
                                    ToolOutcome::Failed
                                };
                                let answer = match result {
                                    Ok(text) | Err(Error::Tool(text)) => text,
                                    Err(Error::Cancelled) => format!(
                                        "Sub-agent session {} was cancelled before starting. No child request was sent.",
                                        child.id
                                    ),
                                    Err(error) => format!("Sub-agent session {}: {error}", child.id),
                                };
                                let text = save_result(context, &child.id, answer, heading, limit).await?;
                                parent.publish_delegation_result(
                                    context,
                                    total,
                                    DelegationResult {
                                        task_index: index,
                                        session_id: child.id.clone(),
                                        outcome,
                                        text: text.clone(),
                                    },
                                ).await?;
                                manager.delete_returned_child(
                                    &child.id, &context.conversation_id, &context.call_id,
                                ).await?;
                                // Preserve single-child failure as a failed tool outcome.
                                Ok(if total == 1 && outcome != ToolOutcome::Completed {
                                    Err(failure(text))
                                } else {
                                    Ok(text)
                                })
                            }
                        },
                    );
                    let settled = futures_util::future::join_all(executions).await;
                    // Never short circuit execution on child/checkpoint/deletion failure.
                    let results: Vec<Result<String>> =
                        settled.into_iter().collect::<Result<_>>()?;
                    check_cancel(&context.cancel)?;
                    if total == 1 {
                        return results.into_iter().next().ok_or(Error::Internal)?;
                    }
                    Ok(results
                        .into_iter()
                        .collect::<Result<Vec<_>>>()?
                        .join("\n\n"))
                })
            }),
        }))
    }
}

fn title_schema() -> serde_json::Value {
    serde_json::json!({
        "type": "string", "minLength": 1, "maxLength": 60,
        "description": "Super concise title describing the sub-agent task: use 2–5 words, at most 60 characters, on one line without control characters."
    })
}

struct Task {
    text: String,
    attachments: Vec<String>,
}

fn parse_task(args: &Arguments) -> Result<(Task, String)> {
    let task = string(args, "task", 16 * 1024)?;
    if task.trim().is_empty() {
        return Err(failure("Each task must be nonempty."));
    }
    let title = args
        .get("title")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| failure("Each task requires a string title."))?;
    if title.trim().is_empty()
        || title.chars().count() > 60
        || title
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Err(failure(
            "Each title must be nonempty, single-line, contain no control characters, and be at most 60 characters.",
        ));
    }
    let attachments = attachments::parse(args)?;
    Ok((
        Task {
            text: task,
            attachments,
        },
        title.to_owned(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn titles_preserve_explicit_text_and_count_characters_not_bytes() {
        for title in ["X".to_owned(), "é".repeat(60)] {
            let args = serde_json::json!({"task": "A longer task, not the title", "title": title});
            let (task, saved_title) = parse_task(args.as_object().unwrap()).unwrap();
            assert_eq!(task.text, "A longer task, not the title");
            assert_eq!(saved_title, title);
        }
    }
}
