mod support;

use async_trait::async_trait;
use exec_agent::{Error, Result, core::*, manager::AgentManager, storage::JsonConversationStore};
use serde_json::json;
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicUsize, Ordering},
};
use support::*;
use tokio_util::sync::CancellationToken;

struct Probe {
    name: &'static str,
    available: AtomicBool,
    inner: Arc<dyn Tool>,
    preparations: AtomicUsize,
    saved: AtomicUsize,
}
impl Probe {
    fn new() -> Arc<Self> {
        Self::named("change")
    }
    fn named(name: &'static str) -> Arc<Self> {
        Arc::new(Self {
            name,
            available: AtomicBool::new(true),
            inner: tool(Some("effect"), |_| async { Ok("done".into()) }),
            preparations: AtomicUsize::new(0),
            saved: AtomicUsize::new(0),
        })
    }
}
#[async_trait]
impl Tool for Probe {
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: self.name.into(),
            ..self.inner.definition()
        }
    }
    fn availability(&self, _: &ToolContext) -> RuntimeToolAvailability {
        if self.available.load(Ordering::SeqCst) {
            RuntimeToolAvailability::available()
        } else {
            RuntimeToolAvailability::unavailable("Probe capability is unavailable.")
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        self.preparations.fetch_add(1, Ordering::SeqCst);
        self.inner.prepare(args, context).await
    }
    async fn result_saved(&self, _: &str, _: &str) -> Result<()> {
        self.saved.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

#[tokio::test]
async fn disabled_tools_filter_catalog_preserve_history_and_cannot_execute() {
    let provider = FakeProvider::new(vec![
        response(vec![call("disabled"), ProviderEvent::Done]),
        answer(),
        response(vec![call("enabled"), ProviderEvent::Done]),
        answer(),
        answer(),
        answer(),
    ]);
    let probe = Probe::new();
    let mut options =
        ConversationOptions::new(provider.clone(), "fake", "/isolated-test-workspace");
    options.tools = vec![probe.clone()];
    options.metadata.disabled_tools = vec!["change".into()];
    let c = Conversation::new(options, None).unwrap();
    assert_eq!(
        complete(c.submit("act".into()).unwrap()).await.state,
        OperationState::Completed
    );
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
    assert_eq!(probe.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(probe.saved.load(Ordering::SeqCst), 0);
    assert!(c.snapshot().approval.is_none());
    for request in provider.requests.lock().unwrap().iter() {
        assert!(request.tools.is_empty());
        assert!(!request.instructions.contains("enabled tools"));
        assert!(
            !request
                .messages
                .iter()
                .any(|message| matches!(message, ContextMessage::ToolAvailability { .. }))
        );
    }
    let snapshot = serde_json::to_value(c.snapshot()).unwrap();
    assert!(snapshot.get("toolAvailability").is_none());
    assert_eq!(snapshot["messages"].as_array().unwrap().len(), 4);
    c.update_disabled_tools(vec![]).await.unwrap();
    assert_eq!(
        complete(c.submit("act again".into()).unwrap()).await.state,
        OperationState::Completed
    );
    assert_eq!(
        outcomes(&c),
        [ToolOutcome::NotExecuted, ToolOutcome::Completed]
    );
    assert_eq!(probe.preparations.load(Ordering::SeqCst), 1);
    assert_eq!(probe.saved.load(Ordering::SeqCst), 1);
    let history = c.snapshot().messages;
    c.update_disabled_tools(vec!["change".into()])
        .await
        .unwrap();
    complete(c.submit("continue without tools".into()).unwrap()).await;
    assert!(c.snapshot().messages.starts_with(&history));
    c.update_disabled_tools(vec![]).await.unwrap();
    complete(c.submit("tools re-enabled".into()).unwrap()).await;
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 6);
    for (request, enabled) in requests.iter().zip([false, false, true, true, false, true]) {
        assert_eq!(
            request.tools,
            if enabled {
                vec![probe.definition()]
            } else {
                vec![]
            }
        );
        assert_eq!(request.instructions, requests[0].instructions);
        assert_eq!(request.messages.len(), request.message_ids.len());
    }
    for pair in requests.windows(2) {
        assert!(pair[1].messages.starts_with(&pair[0].messages));
        assert!(pair[1].message_ids.starts_with(&pair[0].message_ids));
    }
    assert!(requests[4].messages.iter().any(|message| {
        matches!(message, ContextMessage::Assistant { calls, .. }
            if calls.iter().any(|call| call.id == "enabled" && call.name == "change"))
    }));
    assert!(requests[4].messages.iter().any(|message| {
        matches!(message, ContextMessage::Tool { call_id, text, outcome: ToolOutcome::Completed }
            if call_id == "enabled" && text == "done")
    }));
    assert!(c.record().tool_availability.is_empty());
    c.record().validate().unwrap();
}

#[tokio::test]
async fn restored_policy_rows_keep_their_ids_but_new_requests_use_only_schemas() {
    let p = FakeProvider::new(vec![answer(), answer()]);
    let c = conversation(p.clone(), vec![Probe::new()]);
    complete(c.submit("old turn".into()).unwrap()).await;
    let mut legacy = c.record();
    legacy.version = 11;
    let id = new_id();
    legacy.tool_availability.push(ToolAvailability {
        id: id.clone(),
        after_message_id: legacy.messages[0].id().into(),
        enabled: vec!["change".into()],
    });
    let restored = Conversation::new(options(p.clone(), vec![Probe::new()]), Some(legacy)).unwrap();
    restored
        .update_disabled_tools(vec!["change".into()])
        .await
        .unwrap();
    complete(restored.submit("next turn".into()).unwrap()).await;
    let requests = p.requests.lock().unwrap();
    assert!(requests[1].tools.is_empty());
    assert_eq!(requests[1].message_ids[1], id);
    assert_eq!(requests[1].messages.len(), 4);
    assert_eq!(restored.record().tool_availability.len(), 1);
}

#[tokio::test]
async fn a_newly_available_tool_cannot_run_without_an_offer() {
    let probe = Probe::new();
    probe.available.store(false, Ordering::SeqCst);
    let toggled = probe.clone();
    let provider = FakeProvider::new(vec![
        script(move |request| {
            assert!(request.tools.is_empty());
            toggled.available.store(true, Ordering::SeqCst);
            response(vec![call("not-offered"), ProviderEvent::Done])(request)
        }),
        answer(),
    ]);
    let c = conversation(provider.clone(), vec![probe.clone()]);
    let operation = complete(c.submit("act".into()).unwrap()).await;
    assert_eq!(operation.state, OperationState::Completed);
    assert_eq!(probe.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(probe.saved.load(Ordering::SeqCst), 0);
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests[1].tools, [probe.definition()]);
    assert!(
        matches!(requests[1].messages.last(), Some(ContextMessage::Tool {call_id, text, outcome: ToolOutcome::NotExecuted}) if call_id == "not-offered" && text.contains("not offered"))
    );
    c.record().validate().unwrap();
}

#[tokio::test]
async fn capability_changes_filter_catalog_and_are_checked_again_before_preparation() {
    let probe = Probe::new();
    let unavailable = probe.clone();
    let provider = FakeProvider::new(vec![
        script(move |_| {
            unavailable.available.store(false, Ordering::SeqCst);
            Box::pin(futures_util::stream::iter([
                Ok(call("unavailable")),
                Ok(ProviderEvent::Done),
            ]))
        }),
        answer(),
    ]);
    let c = conversation(provider.clone(), vec![probe.clone()]);
    let names = vec!["change".into()];
    assert_eq!(
        c.tool_availability(&names, "fake", None, None)["change"],
        RuntimeToolAvailability::available()
    );
    complete(c.submit("act".into()).unwrap()).await;
    assert_eq!(
        c.tool_availability(&names, "fake", None, None)["change"],
        RuntimeToolAvailability::unavailable("Probe capability is unavailable.")
    );
    assert_eq!(probe.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(probe.saved.load(Ordering::SeqCst), 0);
    assert!(c.snapshot().approval.is_none());
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[0].tools, [probe.definition()]);
    assert!(requests[1].tools.is_empty());
    assert_eq!(requests[0].instructions, requests[1].instructions);
    assert!(requests[1].messages.starts_with(&requests[0].messages));
    assert!(
        requests[1]
            .message_ids
            .starts_with(&requests[0].message_ids)
    );
    assert!(matches!(
        requests[1].messages.last(),
        Some(ContextMessage::Tool {
            outcome: ToolOutcome::NotExecuted,
            ..
        })
    ));
}

#[tokio::test]
async fn approval_cannot_restore_a_revoked_capability() {
    let probe = Probe::new();
    let provider = FakeProvider::new(vec![
        response(vec![call("pending"), ProviderEvent::Done]),
        answer(),
    ]);
    let c = conversation(provider, vec![probe.clone()]);
    let run = c.submit("act".into()).unwrap();
    let pending = approval(&c).await;
    probe.available.store(false, Ordering::SeqCst);
    assert!(c.resolve_approval(&run.operation_id, &pending.id, true));
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(probe.preparations.load(Ordering::SeqCst), 1);
    assert_eq!(probe.saved.load(Ordering::SeqCst), 0);
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
}

#[tokio::test]
async fn failed_response_checkpoint_prevents_inference_without_retry() {
    let provider = FakeProvider::new(vec![]);
    let mut opts = options(provider.clone(), vec![Probe::new()]);
    opts.checkpoint = Some(checkpoint(|record| async move {
        if matches!(
            record.messages.last(),
            Some(Message::Assistant {
                status: MessageStatus::Streaming,
                ..
            })
        ) {
            Err(Error::Storage)
        } else {
            Ok(())
        }
    }));
    let c = Conversation::new(opts, None).unwrap();
    assert_eq!(
        complete(c.submit("act".into()).unwrap()).await.state,
        OperationState::Failed
    );
    assert_eq!(provider.count(), 0);
    assert!(c.snapshot().storage_error.is_some());
    assert!(matches!(c.submit("blocked".into()), Err(Error::Storage)));
}

#[tokio::test]
async fn live_selection_bounds_inflight_calls_and_refreshes_the_next_offer() {
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let (ready, proceed) = (entered.clone(), release.clone());
    let provider = FakeProvider::new(vec![
        script(move |_| {
            Box::pin(async_stream::try_stream! {
                ready.cancel();
                proceed.cancelled().await;
                yield call("revoked");
                yield named_call("read_file", "not-offered");
                yield named_call("edit_file", "read-not-offered");
                yield ProviderEvent::Done;
            })
        }),
        response(vec![named_call("edit_file", "fresh"), ProviderEvent::Done]),
        answer(),
    ]);
    let change = Probe::new();
    let read = Probe::named("read_file");
    let edit = Probe::named("edit_file");
    let mut opts = options(
        provider.clone(),
        vec![change.clone(), read.clone(), edit.clone()],
    );
    opts.metadata.disabled_tools = vec!["read_file".into()];
    opts.metadata.ask_tools = Some(vec![]);
    let c = Conversation::new(opts, None).unwrap();
    let run = c.submit("act".into()).unwrap();
    entered.cancelled().await;
    c.update_disabled_tools(vec!["change".into()])
        .await
        .unwrap();
    release.cancel();
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(
        outcomes(&c),
        [
            ToolOutcome::NotExecuted,
            ToolOutcome::NotExecuted,
            ToolOutcome::NotExecuted,
            ToolOutcome::Completed
        ]
    );
    assert_eq!(change.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(read.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(edit.preparations.load(Ordering::SeqCst), 1);
    let requests = provider.requests.lock().unwrap();
    assert!(requests[0].tools.contains(&change.definition()));
    assert!(!requests[0].tools.contains(&read.definition()));
    assert!(!requests[1].tools.contains(&change.definition()));
    assert!(requests[1].tools.contains(&read.definition()));
}

#[tokio::test]
async fn disabling_secondary_access_while_prompting_blocks_preparation_or_execution() {
    for ask in ["read_file", "edit_file"] {
        let edit = Probe::named("edit_file");
        let provider = FakeProvider::new(vec![
            response(vec![named_call("edit_file", "edit"), ProviderEvent::Done]),
            answer(),
        ]);
        let mut opts = options(provider, vec![edit.clone(), Probe::named("read_file")]);
        opts.metadata.ask_tools = Some(vec![ask.into()]);
        let c = Conversation::new(opts, None).unwrap();
        let run = c.submit("act".into()).unwrap();
        let pending = approval(&c).await;
        let updated = c
            .update_disabled_tools(vec!["read_file".into()])
            .await
            .unwrap();
        assert_eq!(updated.approval.as_ref(), Some(&pending));
        assert!(c.resolve_approval_with_scope(&run.operation_id, &pending.id, true, true));
        assert_eq!(complete(run).await.state, OperationState::Completed);
        assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
        assert_eq!(
            edit.preparations.load(Ordering::SeqCst),
            usize::from(ask == "edit_file")
        );
        assert_eq!(edit.saved.load(Ordering::SeqCst), 0);
        assert_eq!(c.snapshot().metadata, updated.metadata);
    }
}

#[tokio::test]
async fn selections_publish_only_after_save_and_failed_save_blocks_work() {
    for fail in [false, true] {
        let entered = CancellationToken::new();
        let release = CancellationToken::new();
        let mut opts = options(FakeProvider::new(vec![]), vec![Probe::new()]);
        opts.checkpoint = Some(checkpoint({
            let entered = entered.clone();
            let release = release.clone();
            move |record| {
                assert_eq!(record.metadata.disabled_tools, ["change"]);
                let entered = entered.clone();
                let release = release.clone();
                async move {
                    entered.cancel();
                    release.cancelled().await;
                    if fail { Err(Error::Storage) } else { Ok(()) }
                }
            }
        }));
        let c = Conversation::new(opts, None).unwrap();
        let updating = c.clone();
        let task =
            tokio::spawn(
                async move { updating.update_disabled_tools(vec!["change".into()]).await },
            );
        entered.cancelled().await;
        assert!(c.snapshot().metadata.disabled_tools.is_empty());
        assert!(matches!(c.submit("blocked".into()), Err(Error::Busy)));
        release.cancel();
        let result = task.await.unwrap();
        if fail {
            assert_eq!(result.unwrap_err(), Error::Storage);
            assert!(c.snapshot().metadata.disabled_tools.is_empty());
            assert!(matches!(c.submit("blocked".into()), Err(Error::Storage)));
        } else {
            assert_eq!(result.unwrap().metadata.disabled_tools, ["change"]);
        }
    }
}

#[tokio::test]
async fn selections_survive_restart_forks_and_temporarily_missing_tools() {
    let profile = directory();
    let workspace = directory();
    let provider = FakeProvider::new(vec![answer(), answer(), answer(), answer()]);
    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![Probe::new()]),
    )
    .await
    .unwrap();
    let c = manager
        .create_session(
            provider.clone(),
            vec![Probe::new()],
            Some("fake".into()),
            workspace.path().to_string_lossy().into_owned(),
            None,
            Some(vec!["change".into(), "delegate".into()]),
        )
        .await
        .unwrap();
    let fork = manager
        .fork(&c.id, provider.clone(), vec![Probe::new()])
        .await
        .unwrap();
    assert_eq!(
        fork.snapshot().metadata.disabled_tools,
        ["change", "delegate"]
    );
    complete(fork.submit("inherited selection".into()).unwrap()).await;
    fork.update_disabled_tools(vec![]).await.unwrap();
    complete(fork.submit("fork selection changed".into()).unwrap()).await;
    assert_eq!(c.snapshot().metadata.disabled_tools, ["change", "delegate"]);
    manager.close().await.unwrap();
    // An unavailable tool in persisted metadata must not make a session unreadable.
    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![]),
    )
    .await
    .unwrap();
    let restored = manager.get(&c.id).unwrap();
    assert_eq!(
        restored.snapshot().metadata.disabled_tools,
        ["change", "delegate"]
    );
    let restored_fork = manager.get(&fork.id).unwrap();
    assert!(restored_fork.snapshot().metadata.disabled_tools.is_empty());
    complete(restored.submit("restored selection".into()).unwrap()).await;
    complete(restored_fork.submit("missing change tool".into()).unwrap()).await;
    restored.update_disabled_tools(vec![]).await.unwrap();
    manager.close().await.unwrap();
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 4);
    for (request, names) in
        requests
            .iter()
            .zip([vec![], vec!["change", "delegate"], vec![], vec!["delegate"]])
    {
        assert_eq!(
            request
                .tools
                .iter()
                .map(|d| d.name.as_str())
                .collect::<Vec<_>>(),
            names
        );
        assert_eq!(request.messages.len(), request.message_ids.len());
    }
    assert!(requests[3].messages.starts_with(&requests[1].messages));
    assert!(
        requests[3]
            .message_ids
            .starts_with(&requests[1].message_ids)
    );
}

fn named_call(name: &str, id: &str) -> ProviderEvent {
    let ProviderEvent::ToolCall(mut tool_call) = call(id) else {
        unreachable!()
    };
    tool_call.name = name.into();
    ProviderEvent::ToolCall(tool_call)
}

fn preview_calls(phase: &str) -> Script {
    response(vec![
        named_call("inspect_file", &format!("inspect-{phase}")),
        named_call("show_file", &format!("show-{phase}")),
        ProviderEvent::Done,
    ])
}

#[tokio::test]
async fn every_preview_deny_blocks_both_schemas_and_calls_until_reenabled() {
    for deny in ["show_file", "inspect_file"] {
        let provider = FakeProvider::new(vec![
            preview_calls("off"),
            answer(),
            preview_calls("on"),
            answer(),
        ]);
        let inspect = Probe::named("inspect_file");
        let show = Probe::named("show_file");
        let mut opts = options(
            provider.clone(),
            vec![
                inspect.clone(),
                show.clone(),
                Probe::named("edit_file"),
                Probe::named("read_file"),
            ],
        );
        opts.settings.auto_approve = true;
        let c = Conversation::new(opts, None).unwrap();
        let snapshot = c.update_disabled_tools(vec![deny.into()]).await.unwrap();
        assert_eq!(snapshot.metadata.disabled_tools, ["show_file"]);
        complete(c.submit("disabled".into()).unwrap()).await;
        assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted; 2], "{deny}");
        for probe in [&inspect, &show] {
            assert_eq!(probe.preparations.load(Ordering::SeqCst), 0);
        }
        c.update_disabled_tools(vec![]).await.unwrap();
        complete(c.submit("enabled".into()).unwrap()).await;
        assert_eq!(&outcomes(&c)[2..], &[ToolOutcome::Completed; 2]);
        for probe in [&inspect, &show] {
            assert_eq!(probe.preparations.load(Ordering::SeqCst), 1);
        }
        let requests = provider.requests.lock().unwrap();
        assert_eq!(requests.len(), 4);
        for (i, request) in requests.iter().enumerate() {
            let expected = if i < 2 {
                &["edit_file", "read_file"][..]
            } else {
                &["edit_file", "inspect_file", "read_file", "show_file"][..]
            };
            assert_eq!(
                request
                    .tools
                    .iter()
                    .map(|d| d.name.as_str())
                    .collect::<Vec<_>>(),
                expected
            );
        }
    }
}

#[test]
fn old_records_default_to_all_tools_and_invalid_names_are_rejected() {
    let c = conversation(FakeProvider::new(vec![]), vec![]);
    let mut value = serde_json::to_value(c.record()).unwrap();
    value["metadata"]
        .as_object_mut()
        .unwrap()
        .remove("disabledTools");
    let old: ConversationRecord = serde_json::from_value(value).unwrap();
    assert!(old.recover().unwrap().metadata.disabled_tools.is_empty());
    // Availability queries have a stricter syntax and a 128-name limit. Saved
    // selections retain their original 256-name, non-whitespace contract.
    let retained: Vec<_> = (0..256).map(|n| format!("legacy.tool/{n}")).collect();
    let mut record = c.record();
    record.metadata.disabled_tools = retained.clone();
    record.validate().unwrap();
    let library = LibraryConfiguration {
        default_disabled_tools: retained,
        ..Default::default()
    };
    library.validate().unwrap();
    for names in [
        vec!["".into()],
        vec!["change".into(), "change".into()],
        vec!["bad\0name".into()],
        vec!["bad name".into()],
        vec!["x".repeat(129)],
        vec!["change".into(); 257],
        (0..257).map(|n| format!("legacy.tool/{n}")).collect(),
    ] {
        let mut record = c.record();
        record.metadata.disabled_tools = names;
        assert!(record.validate().is_err());
    }
}

#[tokio::test]
async fn delegated_children_inherit_enforcement_and_cannot_change_selection() {
    let workspace = directory();
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let child_waiting = CancellationToken::new();
    let provider = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::ToolCall(ToolCall {
                id: "delegate".into(),
                name: "delegate".into(),
                arguments: json!({"task":"inspect", "title":"Child"})
                    .as_object()
                    .unwrap()
                    .clone(),
            }),
            ProviderEvent::Done,
        ]),
        script({
            let entered = entered.clone();
            let release = release.clone();
            move |request| {
                Box::pin(async_stream::try_stream! {
                    assert_eq!(request.tools.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(), ["edit_file"]);
                    entered.cancel();
                    release.cancelled().await;
                    yield named_call("create_illustration", "forbidden-draft");
                    yield named_call("inspect_file", "forbidden-inspect");
                    yield named_call("show_file", "forbidden-show");
                    yield named_call("edit_file", "allowed-edit");
                    yield ProviderEvent::Done;
                })
            }
        }),
        // Keep the child running until the parent cancellation is exercised.
        waiting(child_waiting.clone()),
    ]);
    let manager = Arc::new(AgentManager::default());
    let mut library = manager.library_configuration().unwrap();
    library.automatic_titles = false;
    library.default_ask_tools = Some(vec!["read_file".into()]);
    manager.update_library(library).await.unwrap();
    let inspect = Probe::named("inspect_file");
    let show = Probe::named("show_file");
    let author = Probe::named("create_illustration");
    let edit = Probe::named("edit_file");
    let tools: Vec<Arc<dyn Tool>> =
        vec![inspect.clone(), show.clone(), author.clone(), edit.clone()];
    let parent = manager
        .create_session(
            provider.clone(),
            tools.clone(),
            Some("fake".into()),
            workspace.path().to_string_lossy().into_owned(),
            None,
            Some(vec!["create_illustration".into(), "inspect_file".into()]),
        )
        .await
        .unwrap();
    let run = manager.submit(&parent.id, "delegate".into()).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    let child = manager
        .list()
        .unwrap()
        .into_iter()
        .find(|s| s.metadata.parent.is_some())
        .unwrap();
    assert_eq!(
        child.metadata.disabled_tools,
        ["create_illustration", "show_file"]
    );
    assert_eq!(child.metadata.ask_tools, Some(vec!["read_file".into()]));
    let child = manager.get(&child.id).unwrap();
    release.cancel();
    let pending = approval(&child).await;
    assert_eq!(pending.call.id, "allowed-edit");
    assert!(child.resolve_approval_with_scope(&pending.operation_id, &pending.id, true, false));
    tokio::time::timeout(std::time::Duration::from_secs(5), child_waiting.cancelled())
        .await
        .unwrap();
    // Fork while the child still exists: cancelled delegates are now removed
    // after their bounded results have been checkpointed in the parent.
    let fork = manager
        .fork(&child.id, provider.clone(), tools.clone())
        .await
        .unwrap();
    assert!(fork.snapshot().metadata.parent.is_none());
    assert_eq!(
        fork.snapshot().metadata.disabled_tools,
        child.snapshot().metadata.disabled_tools
    );
    fork.update_disabled_tools(vec![]).await.unwrap();
    parent.cancel(&run.operation_id);
    complete(run).await;
    assert!(manager.get(&child.id).is_err());
    assert_eq!(
        outcomes(&child),
        [
            ToolOutcome::NotExecuted,
            ToolOutcome::NotExecuted,
            ToolOutcome::NotExecuted,
            ToolOutcome::Completed
        ]
    );
    assert_eq!(author.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(edit.preparations.load(Ordering::SeqCst), 1);
    assert_eq!(inspect.preparations.load(Ordering::SeqCst), 0);
    assert_eq!(show.preparations.load(Ordering::SeqCst), 0);
    // Restoring an idle child must still reject selection changes on policy,
    // rather than merely because the live child is busy or already disposed.
    let record = child.record();
    let mut options =
        ConversationOptions::new(provider, record.model.clone(), record.workspace.clone());
    options.tools = tools;
    let restored = Conversation::new(options, Some(record)).unwrap();
    assert!(matches!(
        restored.update_disabled_tools(vec![]).await,
        Err(Error::Invalid(
            "Sub-agents inherit their parent's tool selection."
        ))
    ));
    manager.close().await.unwrap();
}

#[tokio::test]
async fn once_then_session_decision_applies_to_the_read_group_in_the_same_batch() {
    for allow in [true, false] {
        let provider = FakeProvider::new(vec![
            response(vec![
                named_call("list_files", "one"),
                named_call("read_file", "two"),
                named_call("list_files", "three"),
                ProviderEvent::Done,
            ]),
            answer(),
        ]);
        let list = Probe::named("list_files");
        let read = Probe::named("read_file");
        let mut opts = options(provider, vec![list.clone(), read.clone()]);
        opts.settings.auto_approve = true;
        opts.metadata.ask_tools = Some(vec![
            "list_files".into(),
            "read_file".into(),
            "edit_file".into(),
        ]);
        let c = Conversation::new(opts, None).unwrap();
        let run = c.submit("read".into()).unwrap();
        let first = approval(&c).await;
        assert_eq!(first.call.id, "one");
        assert_eq!(list.preparations.load(Ordering::SeqCst), 0);
        assert!(c.resolve_approval_with_scope(&run.operation_id, &first.id, true, false));
        let second = approval(&c).await;
        assert_eq!(second.call.id, "two");
        assert!(!c.resolve_approval_with_scope(&run.operation_id, &first.id, !allow, true));
        assert!(c.resolve_approval_with_scope(&run.operation_id, &second.id, allow, true));
        assert_eq!(complete(run).await.state, OperationState::Completed);
        let policy = c.snapshot().metadata;
        assert_eq!(policy.ask_tools.unwrap(), ["edit_file"]);
        assert_eq!(policy.disabled_tools.is_empty(), allow);
        assert_eq!(
            list.preparations.load(Ordering::SeqCst),
            1 + usize::from(allow)
        );
        assert_eq!(read.preparations.load(Ordering::SeqCst), usize::from(allow));
        if !allow {
            assert_eq!(
                outcomes(&c),
                [
                    ToolOutcome::Completed,
                    ToolOutcome::Denied,
                    ToolOutcome::NotExecuted
                ]
            );
        }
    }
}
