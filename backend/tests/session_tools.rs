mod support;

use async_trait::async_trait;
use exec_agent::{Error, Result, core::*, manager::AgentManager, storage::JsonConversationStore};
use serde_json::json;
use std::sync::{
    Arc, Mutex,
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
        assert!(request.instructions.contains("Use the provided tools"));
        assert!(
            request
                .messages
                .contains(&ContextMessage::ToolAvailability { enabled: vec![] })
        );
    }
    assert_eq!(c.record().tool_availability.len(), 1);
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
    assert_eq!(c.record().tool_availability.len(), 2);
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
    assert!(
        matches!(requests[2].messages.last(), Some(ContextMessage::ToolAvailability { enabled }) if enabled == &["change"])
    );
    assert!(requests[4].messages.iter().any(|message| {
        matches!(message, ContextMessage::Assistant { calls, .. }
            if calls.iter().any(|call| call.id == "enabled" && call.name == "change"))
    }));
    assert!(requests[4].messages.iter().any(|message| {
        matches!(message, ContextMessage::Tool { call_id, text, outcome: ToolOutcome::Completed }
            if call_id == "enabled" && text == "done")
    }));
    assert_eq!(c.record().tool_availability.len(), 4);
    c.record().validate().unwrap();
}

#[tokio::test]
async fn only_net_changes_append_at_requests_and_restore_preserves_order_and_ids() {
    let provider = FakeProvider::new(vec![answer(), answer(), answer(), answer(), answer()]);
    let a = Probe::new();
    let z = Probe::named("zeta");
    let saved = Arc::new(Mutex::new(Vec::new()));
    let mut opts = options(provider.clone(), vec![z.clone(), a.clone()]);
    opts.checkpoint = Some(checkpoint({
        let saved = saved.clone();
        move |record| {
            record.validate().unwrap();
            saved.lock().unwrap().push(record);
            async { Ok(()) }
        }
    }));
    let c = Conversation::new(opts, None).unwrap();
    c.update_disabled_tools(vec!["change".into()])
        .await
        .unwrap();
    c.update_disabled_tools(vec![]).await.unwrap();
    assert!(c.record().tool_availability.is_empty());
    complete(c.submit("first".into()).unwrap()).await;
    let initial = c.record().tool_availability;
    assert_eq!(initial.len(), 1);
    assert_eq!(initial[0].enabled, ["change", "zeta"]);
    c.update_disabled_tools(vec!["zeta".into(), "change".into()])
        .await
        .unwrap();
    c.update_disabled_tools(vec![]).await.unwrap();
    complete(c.submit("back to the same set".into()).unwrap()).await;
    assert_eq!(c.record().tool_availability, initial);
    c.update_disabled_tools(vec!["change".into()])
        .await
        .unwrap();
    c.update_disabled_tools(vec!["change".into(), "zeta".into()])
        .await
        .unwrap();
    c.update_disabled_tools(vec!["zeta".into(), "change".into()])
        .await
        .unwrap();
    assert_eq!(c.record().tool_availability, initial);
    complete(c.submit("both disabled".into()).unwrap()).await;
    let history = c.record().tool_availability;
    assert_eq!(history.len(), 2);
    assert!(history[1].enabled.is_empty());
    // Restore from serialized data with the registry supplied in a different order.
    let record = serde_json::from_slice(&serde_json::to_vec(&c.record()).unwrap()).unwrap();
    let restored = Conversation::new(
        options(provider.clone(), vec![a.clone(), z.clone()]),
        Some(record),
    )
    .unwrap();
    complete(restored.submit("restored".into()).unwrap()).await;
    assert_eq!(restored.record().tool_availability, history);
    {
        let requests = provider.requests.lock().unwrap();
        for (index, request) in requests.iter().enumerate() {
            let expected: &[&str] = if index < 2 { &["change", "zeta"] } else { &[] };
            assert_eq!(
                request
                    .tools
                    .iter()
                    .map(|d| d.name.as_str())
                    .collect::<Vec<_>>(),
                expected
            );
            assert_eq!(request.instructions, requests[0].instructions);
            assert_eq!(request.messages.len(), request.message_ids.len());
        }
        for pair in requests.windows(2) {
            assert!(pair[1].messages.starts_with(&pair[0].messages));
            assert!(pair[1].message_ids.starts_with(&pair[0].message_ids));
        }
    }
    assert!(saved.lock().unwrap().iter().any(|record| {
        record.tool_availability == initial
            && matches!(
                record.messages.last(),
                Some(Message::Assistant {
                    status: MessageStatus::Streaming,
                    ..
                })
            )
    }));
    // Legacy history acquires a current policy only at its next request, without
    // inserting a synthetic instruction into already-sent history.
    let mut legacy = restored.record();
    legacy.version = 9;
    legacy.tool_availability.clear();
    let restored = Conversation::new(options(provider.clone(), vec![z, a]), Some(legacy)).unwrap();
    assert!(restored.record().tool_availability.is_empty());
    complete(restored.submit("legacy continuation".into()).unwrap()).await;
    assert_eq!(restored.record().tool_availability.len(), 1);
    let requests = provider.requests.lock().unwrap();
    assert!(
        matches!(requests[4].messages.last(), Some(ContextMessage::ToolAvailability { enabled }) if enabled.is_empty())
    );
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
    assert!(
        matches!(requests[1].messages.last(), Some(ContextMessage::ToolAvailability { enabled }) if enabled.is_empty())
    );
    let mut invalid = c.record();
    invalid.tool_availability[0].after_message_id = invalid.messages[1].id().into();
    assert!(
        invalid.validate().is_err(),
        "policy must not split tool calls/results"
    );
    let mut invalid = c.record();
    invalid.tool_availability[0].id = invalid.messages[0].id().into();
    assert!(invalid.validate().is_err(), "context IDs must be unique");
    let mut invalid = c.record();
    invalid.tool_availability[0].after_message_id = new_id();
    assert!(invalid.validate().is_err(), "policy anchors must exist");
}

#[tokio::test]
async fn failed_availability_checkpoint_prevents_inference_without_retry() {
    let provider = FakeProvider::new(vec![]);
    let mut opts = options(provider.clone(), vec![Probe::new()]);
    opts.checkpoint = Some(checkpoint(|record| async move {
        if record.tool_availability.is_empty() {
            Ok(())
        } else {
            Err(Error::Storage)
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
async fn selection_is_immutable_during_inference_and_pending_approval() {
    let entered = CancellationToken::new();
    let c = conversation(
        FakeProvider::new(vec![waiting(entered.clone())]),
        vec![Probe::new()],
    );
    let run = c.submit("hold".into()).unwrap();
    entered.cancelled().await;
    assert_eq!(
        c.update_disabled_tools(vec!["change".into()])
            .await
            .unwrap_err(),
        Error::Busy
    );
    assert!(c.snapshot().metadata.disabled_tools.is_empty());
    c.cancel(&run.operation_id);
    complete(run).await;

    let c = conversation(
        FakeProvider::new(vec![
            response(vec![call("approval"), ProviderEvent::Done]),
            answer(),
        ]),
        vec![Probe::new()],
    );
    let run = c.submit("act".into()).unwrap();
    approval(&c).await;
    assert_eq!(
        c.update_disabled_tools(vec!["change".into()])
            .await
            .unwrap_err(),
        Error::Busy
    );
    c.cancel(&run.operation_id);
    complete(run).await;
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

fn probes(names: &[&'static str]) -> Vec<Arc<dyn Tool>> {
    names
        .iter()
        .map(|name| Probe::named(name) as Arc<dyn Tool>)
        .collect()
}

const HTML_CATALOG: &[&str] = &["write_html", "read_html", "inspect_html", "show_html"];
const FILE_CATALOG: &[&str] = &[
    "create_illustration",
    "edit_file",
    "inspect_file",
    "read_file",
    "show_file",
];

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
    for deny in ["show_file", "inspect_file", "inspect_html", "show_html"] {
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
                Probe::named("create_illustration"),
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
                &["create_illustration", "edit_file", "read_file"][..]
            } else {
                FILE_CATALOG
            };
            assert_eq!(
                request
                    .tools
                    .iter()
                    .map(|d| d.name.as_str())
                    .collect::<Vec<_>>(),
                expected
            );
            let enabled = request
                .messages
                .iter()
                .rev()
                .find_map(|m| match m {
                    ContextMessage::ToolAvailability { enabled } => Some(enabled),
                    _ => None,
                })
                .unwrap();
            assert_eq!(enabled, expected);
        }
    }
}

#[tokio::test]
async fn restore_and_fork_migrate_visual_policy_without_rewriting_history() {
    use exec_agent::storage::ConversationStore;
    let profile = directory();
    let old_tools = &["read_html", "show_visual", "write_html"];
    let mut events = old_tools.map(|name| named_call(name, name)).to_vec();
    events.push(ProviderEvent::Done);
    let provider = FakeProvider::new(vec![
        response(events),
        answer(),
        preview_calls("fork"),
        answer(),
        preview_calls("restore"),
        answer(),
    ]);
    let store = JsonConversationStore::open(profile.path()).await.unwrap();
    let manager = AgentManager::open(store, |_| (provider.clone(), probes(old_tools)))
        .await
        .unwrap();
    let mut opts = options(provider.clone(), probes(old_tools));
    opts.settings.auto_approve = true;
    let source = manager.create(opts).await.unwrap();
    complete(source.submit("render".into()).unwrap()).await;
    source
        .update_disabled_tools(vec!["show_visual".into()])
        .await
        .unwrap();
    let mut expected = source.record();
    assert_eq!(
        outcomes(&source),
        vec![ToolOutcome::Completed; old_tools.len()]
    );
    assert_eq!(expected.tool_availability[0].enabled, old_tools.as_slice());
    expected.metadata.disabled_tools =
        ["create_illustration", "edit_file", "read_file", "show_file"]
            .map(String::from)
            .to_vec();
    manager.close().await.unwrap();

    let store = JsonConversationStore::open(profile.path()).await.unwrap();
    let manager = AgentManager::open(store.clone(), |_| (provider.clone(), probes(FILE_CATALOG)))
        .await
        .unwrap();
    assert_eq!(store.load().await.unwrap(), [expected.clone()]);
    let restored = manager.get(&source.id).unwrap();
    assert_eq!(restored.record(), expected);
    let fork = manager
        .fork(&source.id, provider.clone(), probes(FILE_CATALOG))
        .await
        .unwrap();
    assert_eq!(fork.record().tool_availability, expected.tool_availability);
    assert_eq!(fork.record().messages, expected.messages);
    assert_eq!(
        fork.record().metadata.disabled_tools,
        expected.metadata.disabled_tools
    );
    for c in [fork, restored] {
        complete(c.submit("continue".into()).unwrap()).await;
        assert_eq!(
            &outcomes(&c)[old_tools.len()..],
            &[ToolOutcome::NotExecuted; 2]
        );
        assert_eq!(
            c.record().tool_availability.last().unwrap().enabled,
            ["delegate"]
        );
    }
    manager.close().await.unwrap();
}

#[tokio::test]
async fn legacy_visual_only_service_does_not_report_workspace_tools() {
    use exec_agent::service::{ServiceOptions, start_service};
    let service = start_service(ServiceOptions {
        access: http_access(),
        manager: Arc::new(AgentManager::default()),
        provider: FakeProvider::new(vec![]),
        tools: vec![Probe::named("show_visual")],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let client = client::AgentClient::new(service.address).unwrap();
    assert_eq!(client.health().await.unwrap()["toolsEnabled"], false);
    service.close().await.unwrap();
}

#[tokio::test]
async fn custom_catalogs_keep_visual_name_and_migration_preserves_full_legacy_policies() {
    let provider = FakeProvider::new(vec![]);
    let mut tools = probes(HTML_CATALOG);
    tools.push(Probe::named("show_visual"));
    let c = conversation(provider.clone(), tools);
    let legacy = vec!["show_visual".to_owned()];
    assert_eq!(
        c.update_disabled_tools(legacy.clone())
            .await
            .unwrap()
            .metadata
            .disabled_tools,
        legacy
    );
    // A partial catalog can inherit a saved policy, but cannot explicitly select
    // names it doesn't have. The installed successor must not become enabled.
    let mut opts = options(provider.clone(), vec![Probe::named("read_html")]);
    opts.metadata.disabled_tools = legacy.clone();
    let partial = Conversation::new(opts, None).unwrap();
    assert!(!partial.record().metadata.tool_enabled("read_html"));
    assert_eq!(
        partial
            .update_disabled_tools(vec!["show_visual".into(), "inspect_html".into()])
            .await
            .unwrap_err(),
        Error::Invalid("Unknown disabled tool.")
    );

    let mut opts = options(provider.clone(), probes(HTML_CATALOG));
    opts.metadata.disabled_tools = (0..255)
        .map(|i| format!("missing_{i}"))
        .chain(legacy)
        .collect();
    let mut migrated = Conversation::new(opts, None).unwrap().record();
    // Restoring the previous migration through partial and then complete
    // catalogs must retain all 255 unrelated denies and still validate on disk.
    for (catalog, count) in [(&["edit_file"][..], 260), (FILE_CATALOG, 259)] {
        let opts = options(provider.clone(), probes(catalog));
        migrated = Conversation::new(opts, Some(migrated)).unwrap().record();
        assert_eq!(migrated.metadata.disabled_tools.len(), count);
        assert!(!migrated.metadata.tool_enabled("edit_file"));
        migrated.validate().unwrap();
    }
    for enabled in ["edit_file", "create_illustration"] {
        let mut policy = migrated.metadata.clone();
        policy.disabled_tools.retain(|name| name != enabled);
        assert_eq!(policy.disabled_tools.len(), 258);
        policy.validate().unwrap();
        assert!(policy.tool_enabled(enabled));
    }
}

#[test]
fn full_custom_visual_policy_survives_switching_back_to_separate_html_tools() {
    let provider = FakeProvider::new(vec![]);
    let mut tools = probes(FILE_CATALOG);
    tools.push(Probe::named("show_visual"));
    let mut opts = options(provider.clone(), tools);
    // Valid under the original validator: a full expanded family and a
    // separately registered show_visual, plus unrelated retained names.
    opts.metadata.disabled_tools = (0..254)
        .map(|i| format!("missing_{i}"))
        .chain(HTML_CATALOG.iter().map(|name| (*name).into()))
        .chain(["show_visual".into()])
        .collect();
    let combined = Conversation::new(opts, None).unwrap().record();
    combined.validate().unwrap();
    let opts = options(provider, probes(HTML_CATALOG));
    let mut separate = Conversation::new(opts, Some(combined)).unwrap().record();
    separate.validate().unwrap();
    assert_eq!(separate.metadata.disabled_tools.len(), 262);
    for &name in HTML_CATALOG.iter().chain(FILE_CATALOG) {
        assert!(!separate.metadata.tool_enabled(name));
    }
    separate.metadata.disabled_tools.push("unrelated".into());
    assert!(separate.validate().is_err());
}

#[tokio::test]
async fn only_a_retired_html_write_fans_out_to_both_writers() {
    let c = conversation(FakeProvider::new(vec![]), probes(FILE_CATALOG));
    for (name, expected) in [
        ("write_html", &["create_illustration", "edit_file"][..]),
        ("edit_file", &["edit_file"]),
        ("create_illustration", &["create_illustration"]),
        ("read_html", &["read_file"]),
        ("read_file", &["read_file"]),
    ] {
        let snapshot = c.update_disabled_tools(vec![name.into()]).await.unwrap();
        assert_eq!(snapshot.metadata.disabled_tools, expected);
    }
    // Only the authoring executor is installed, but retain the old edit opt-out
    // for a later catalog. A still-registered custom write_html remains distinct.
    for (catalog, expected) in [
        (
            &["create_illustration"][..],
            &["create_illustration", "edit_file"][..],
        ),
        (&["create_illustration", "write_html"], &["write_html"]),
    ] {
        let c = conversation(FakeProvider::new(vec![]), probes(catalog));
        let snapshot = c
            .update_disabled_tools(vec!["write_html".into()])
            .await
            .unwrap();
        assert_eq!(snapshot.metadata.disabled_tools, expected);
    }
    // Collapsing old/new overlap must not conceal malformed requests.
    assert_eq!(
        c.update_disabled_tools(vec!["write_html".into(), "write_html".into()])
            .await
            .unwrap_err(),
        Error::Invalid("Invalid disabled tools.")
    );
}

#[tokio::test]
async fn restore_migrates_only_retired_preview_names_in_partial_catalogs() {
    for (retired, standalone, installed) in [
        ("inspect_html", "show_html", "inspect_file"),
        ("show_html", "inspect_html", "show_file"),
    ] {
        let provider = FakeProvider::new(vec![]);
        let old = conversation(provider.clone(), probes(HTML_CATALOG));
        old.update_disabled_tools(vec![retired.into()])
            .await
            .unwrap();
        let restored = Conversation::new(
            options(provider, probes(&[installed, standalone])),
            Some(old.record()),
        )
        .unwrap();
        let policy = restored.snapshot().metadata;
        assert_eq!(policy.disabled_tools, ["show_file"]);
        assert!(!policy.tool_enabled(installed));
        assert!(policy.tool_enabled(standalone));
        // Both preview spellings select the same permission even if only one
        // executor is installed, without subsuming the custom HTML executor.
        for name in ["show_file", "inspect_file"] {
            let policy = restored
                .update_disabled_tools(vec![name.into()])
                .await
                .unwrap()
                .metadata;
            assert_eq!(policy.disabled_tools, ["show_file"]);
        }
        let policy = restored
            .update_disabled_tools(vec![standalone.into()])
            .await
            .unwrap()
            .metadata;
        assert_eq!(policy.disabled_tools, [standalone]);
        assert!(policy.tool_enabled(installed));
    }
}

#[tokio::test]
async fn html_file_aliases_are_resolved_independently_for_partial_catalogs() {
    let provider = FakeProvider::new(vec![]);
    // The presence of a legacy executor keeps it distinct from the workspace
    // tool of the same generation. Only the absent write_html is retired here.
    let custom = conversation(
        provider.clone(),
        probes(&["show_visual", "edit_file", "read_file", "read_html"]),
    );
    let policy = custom
        .update_disabled_tools(
            ["show_visual", "read_html", "write_html", "edit_file"]
                .map(String::from)
                .to_vec(),
        )
        .await
        .unwrap()
        .metadata
        .disabled_tools;
    assert_eq!(
        policy,
        [
            "create_illustration",
            "edit_file",
            "read_html",
            "show_visual"
        ]
    );

    let partial = conversation(provider.clone(), probes(&["edit_file"]));
    assert_eq!(
        partial
            .update_disabled_tools(vec!["show_visual".into()])
            .await
            .unwrap()
            .metadata
            .disabled_tools,
        [
            "create_illustration",
            "edit_file",
            "inspect_html",
            "read_html",
            "show_html"
        ]
    );
    assert_eq!(
        partial
            .update_disabled_tools(vec!["read_html".into()])
            .await
            .unwrap_err(),
        Error::Invalid("Unknown disabled tool.")
    );

    // Inherited policies, unlike explicit requests, retain unavailable names
    // verbatim until the corresponding replacement is registered.
    let mut opts = options(provider, probes(&["read_file"]));
    opts.metadata.disabled_tools = ["write_html", "read_html", "edit_file"]
        .map(String::from)
        .to_vec();
    assert_eq!(
        Conversation::new(opts, None)
            .unwrap()
            .record()
            .metadata
            .disabled_tools,
        ["edit_file", "read_file", "write_html"]
    );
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
                    assert!(matches!(request.messages.last(), Some(ContextMessage::ToolAvailability { enabled }) if enabled == &["edit_file"]));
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
            Some(vec!["create_illustration".into(), "inspect_html".into()]),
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
    let child = manager.get(&child.id).unwrap();
    release.cancel();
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
