#[path = "support/gated_store.rs"]
#[allow(dead_code)]
mod gated_store;
mod support;
use exec_agent::{
    Error,
    core::*,
    manager::AgentManager,
    service::*,
    storage::{ConversationStore, JsonConversationStore},
    tools::{create_fetch_tool, create_wait_tool},
};
use gated_store::{GatedStore, Write};
use serde_json::json;
use std::{fs, path::Path, sync::Arc};
use support::{client::AgentClient, *};
use tokio_util::sync::CancellationToken;

async fn settled(client: &AgentClient, id: &str) {
    use futures_util::StreamExt;
    let mut events = client.events(id, CancellationToken::new());
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        while let Some(event) = events.next().await {
            let snapshot = match event.unwrap() {
                ServiceEvent::Snapshot { snapshot }
                | ServiceEvent::Runtime {
                    snapshot: Some(snapshot),
                    ..
                } => snapshot,
                _ => continue,
            };
            if snapshot.operation.is_some_and(|op| !op.state.active()) {
                return;
            }
        }
        panic!("missing terminal state");
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn defaults_order_rename_model_and_fork_survive_restart_without_mutating_source() {
    let root = directory();
    let workspace = directory();
    let p = FakeProvider::new(vec![answer(), answer()]);
    let service = start_persistent_service(
        root.path(),
        p.clone(),
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let config = LibraryConfiguration {
        automatic_titles: false,
        default_model: Some("first-model".into()),
        default_disabled_tools: vec!["shell".into()],
        default_ask_tools: None,
        settings: SessionSettings {
            system_prompt: "default prompt".into(),
            effort: None,
            search_model: None,
            auto_approve: false,
        },
        order: vec![],
        folders: vec![],
    };
    client.update_library(config.clone()).await.unwrap();
    let c: ConversationSnapshot = serde_json::from_value(
        client
            .call(
                "POST",
                "/v1/conversations",
                Some(json!({"workspace":workspace.path()})),
            )
            .await
            .unwrap(),
    )
    .unwrap();
    assert_eq!(c.model, "first-model");
    assert_eq!(c.configuration.settings, config.settings);
    client
        .submit(&c.id, "A descriptive initial prompt")
        .await
        .unwrap();
    settled(&client, &c.id).await;
    assert_eq!(
        client.get(&c.id).await.unwrap().metadata.title.as_deref(),
        Some("A descriptive initial prompt")
    );
    client.rename(&c.id, "My session").await.unwrap();
    client.select_model(&c.id, "second-model").await.unwrap();
    let source = client.get(&c.id).await.unwrap();
    assert!(source.metadata.manually_named);
    assert!(source.metadata.activity_at > 0);
    let fork = client.fork(&c.id).await.unwrap();
    assert_ne!(fork.id, c.id);
    assert_eq!(fork.messages, source.messages);
    assert_eq!(fork.configuration, source.configuration);
    assert_eq!(client.get(&c.id).await.unwrap(), source);
    client.submit(&fork.id, "Fork-only input").await.unwrap();
    settled(&client, &fork.id).await;
    assert_eq!(client.get(&c.id).await.unwrap().messages, source.messages);
    assert_eq!(p.requests.lock().unwrap()[1].model, "second-model");
    let mut order = config.clone();
    order.order = vec![fork.id.clone(), c.id.clone()];
    client.update_library(order.clone()).await.unwrap();
    assert_eq!(client.list().await.unwrap()[0]["id"], fork.id);
    service.close().await.unwrap();
    let service = start_persistent_service(
        root.path(),
        p,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    assert_eq!(client.library().await.unwrap(), order);
    assert_eq!(client.get(&c.id).await.unwrap(), source);
    assert_eq!(client.list().await.unwrap()[0]["id"], fork.id);
    service.close().await.unwrap();
}

async fn fork_fixture(
    workspace: &Path,
    provider: Arc<FakeProvider>,
) -> (Service, AgentClient, ConversationSnapshot, Arc<GatedStore>) {
    let store = GatedStore::new(
        JsonConversationStore::open(workspace.join("records"))
            .await
            .unwrap(),
    );
    let tools = vec![
        create_fetch_tool(),
        create_wait_tool(),
        tool(None, |_| async { Ok("existing tool result".into()) }),
    ];
    let manager = AgentManager::open(store.clone(), |_| (provider.clone(), tools.clone()))
        .await
        .unwrap();
    manager
        .update_library(LibraryConfiguration {
            automatic_titles: false,
            ..Default::default()
        })
        .await
        .unwrap();
    let service = start_service(ServiceOptions {
        manager,
        provider,
        tools,
        address: "127.0.0.1:0".parse().unwrap(),
        access: http_access(),
    })
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let body = json!({
        "workspace": workspace, "model": "source-model", "disabledTools": ["fetch_content"],
        "settings": {
            "systemPrompt": "source prompt", "effort": "low",
            "searchModel": "source-search", "autoApprove": true
        }
    });
    let source = serde_json::from_value(
        client
            .call("POST", "/v1/conversations", Some(body))
            .await
            .unwrap(),
    )
    .unwrap();
    (service, client, source, store)
}

#[tokio::test]
async fn running_fork_overrides_are_in_the_first_save_and_first_request() {
    let workspace = directory();
    let entered = CancellationToken::new();
    let provider = FakeProvider::new(vec![waiting(entered.clone()), answer()]);
    let (service, client, source, store) = fork_fixture(workspace.path(), provider.clone()).await;
    client.submit(&source.id, "Source work").await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), entered.cancelled())
        .await
        .unwrap();
    let path = format!("/v1/conversations/{}", source.id);
    client
        .call(
            "PUT",
            &format!("{path}/auto-approve"),
            Some(json!({"autoApprove": false})),
        )
        .await
        .unwrap();
    let running = client.get(&source.id).await.unwrap();
    assert!(running.operation.as_ref().unwrap().state.active());
    assert!(!running.configuration.settings.auto_approve);

    let route = format!("{path}/fork");
    let overrides = json!({
        "model": "fork-model", "systemPrompt": "fork prompt", "effort": "high",
        "searchModel": "fork-search", "disabledTools": ["wait"], "askTools": ["fetch_content"]
    });
    // Inspect the first committed record, before a fork-then-update could patch it.
    let gate = store.gate(Write::Record);
    let request = client.call("POST", &route, Some(overrides));
    tokio::pin!(request);
    tokio::select! {
        result = &mut request => panic!("fork returned before its first save: {result:?}"),
        _ = gated_store::entered(&gate) => (),
    }
    let saved = store
        .load()
        .await
        .unwrap()
        .into_iter()
        .find(|r| r.id != source.id)
        .unwrap();
    gate.release.cancel();
    let fork: ConversationSnapshot = serde_json::from_value(request.await.unwrap()).unwrap();
    assert_eq!(saved.id, fork.id);
    assert_eq!(saved.model, fork.model);
    assert_eq!(saved.configuration.as_ref(), Some(&fork.configuration));
    assert_eq!(saved.metadata.disabled_tools, fork.metadata.disabled_tools);
    assert_eq!(saved.metadata.ask_tools, fork.metadata.ask_tools);
    assert_eq!(fork.metadata.ask_tools, Some(vec!["fetch_content".into()]));
    assert_eq!(fork.model, "fork-model");
    assert_eq!(fork.metadata.disabled_tools, ["wait"]);
    let settings = &fork.configuration.settings;
    assert_eq!(settings.system_prompt, "fork prompt");
    assert_eq!(settings.effort.as_deref(), Some("high"));
    assert_eq!(settings.search_model.as_deref(), Some("fork-search"));
    assert_eq!(
        settings.auto_approve,
        running.configuration.settings.auto_approve
    );

    assert_eq!(provider.count(), 1);
    client.submit(&fork.id, "Fork work").await.unwrap();
    settled(&client, &fork.id).await;
    {
        let requests = provider.requests.lock().unwrap();
        assert_eq!(requests.len(), 2);
        assert!(!requests[0].cancel.is_cancelled());
        assert_eq!(requests[1].model, fork.model);
        assert_eq!(requests[1].effort, settings.effort);
        assert!(requests[1].instructions.contains("fork prompt"));
    }
    assert_eq!(client.get(&source.id).await.unwrap(), running);
    service.close().await.unwrap();
}

#[tokio::test]
async fn investigation_fork_saves_the_completed_exchange_with_the_pruned_history() {
    let workspace = directory();
    let entered = CancellationToken::new();
    let provider = FakeProvider::new(vec![
        response(vec![call("existing-call"), ProviderEvent::Done]),
        held_answer(entered.clone(), CancellationToken::new()),
        answer(),
    ]);
    let (service, client, source, store) = fork_fixture(workspace.path(), provider.clone()).await;
    client.submit(&source.id, "Source work").await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), entered.cancelled())
        .await
        .unwrap();
    let running = client.get(&source.id).await.unwrap();
    assert!(matches!(
        running.messages.last(),
        Some(Message::Assistant {
            status: MessageStatus::Streaming,
            ..
        })
    ));
    let ordinary = client.fork(&source.id).await.unwrap();
    assert_eq!(ordinary.messages.len(), 3);
    assert_eq!(ordinary.messages, running.messages[..3]);
    assert_eq!(
        ordinary.operation.unwrap().state,
        OperationState::Interrupted
    );

    let route = format!("/v1/conversations/{}/fork", source.id);
    let gate = store.gate(Write::Record);
    let request = client.call(
        "POST",
        &route,
        Some(json!({
            "systemPrompt": "fork prompt",
            "investigation": {"quote":"existing passage", "query":"why?", "answer":"**The answer**"}
        })),
    );
    tokio::pin!(request);
    tokio::select! {
        result = &mut request => panic!("fork returned before its first save: {result:?}"),
        _ = gated_store::entered(&gate) => (),
    }
    let saved = store
        .load()
        .await
        .unwrap()
        .into_iter()
        .find(|r| r.id != source.id && r.id != ordinary.id)
        .unwrap();
    assert_eq!(client.list().await.unwrap().as_array().unwrap().len(), 2);
    gate.release.cancel();
    let fork: ConversationSnapshot = serde_json::from_value(request.await.unwrap()).unwrap();
    assert_eq!(fork.id, saved.id);
    assert_eq!(fork.messages, saved.messages);
    assert_eq!(fork.operation, saved.operation);
    saved.validate().unwrap();
    assert!(fork.metadata.parent.is_none());
    assert!(fork.pending_input.is_empty());
    let operation = fork.operation.unwrap();
    assert_eq!(operation.state, OperationState::Completed);
    assert_ne!(operation.id, running.operation.as_ref().unwrap().id);
    assert_eq!(provider.count(), 2);
    assert_eq!(client.get(&source.id).await.unwrap(), running);

    let (inherited, exchange) = fork.messages.split_at(ordinary.messages.len());
    assert_eq!(inherited, ordinary.messages);
    assert!(
        matches!(inherited.last(), Some(Message::Tool { call_id, .. }) if call_id == "existing-call")
    );
    let [
        Message::User {
            id: question_id,
            text: question,
            ..
        },
        Message::Assistant {
            id: answer_id,
            text,
            calls,
            status: MessageStatus::Completed,
        },
    ] = exchange
    else {
        panic!("expected a plain, completed exchange")
    };
    assert_eq!(
        question,
        "Selected text:\nexisting passage\n\nQuestion:\nwhy?"
    );
    assert_eq!(text, "**The answer**");
    assert!(calls.is_empty());
    assert_ne!(question_id, answer_id);
    assert!(
        running
            .messages
            .iter()
            .all(|m| m.id() != question_id && m.id() != answer_id)
    );

    client.submit(&fork.id, "Follow up").await.unwrap();
    settled(&client, &fork.id).await;
    {
        let requests = provider.requests.lock().unwrap();
        assert_eq!(requests.len(), 3);
        assert!(!requests[1].cancel.is_cancelled());
        let followup = &requests[2];
        assert!(followup.instructions.contains("fork prompt"));
        let question_index = followup
            .message_ids
            .iter()
            .position(|id| id == question_id)
            .unwrap();
        assert_eq!(followup.message_ids[question_index + 1], *answer_id);
        assert_eq!(
            followup.messages[question_index..question_index + 2],
            [
                ContextMessage::User {
                    text: question.clone()
                },
                ContextMessage::Assistant {
                    text: text.clone(),
                    calls: vec![]
                },
            ]
        );
        assert!(!followup.incomplete_message_ids.contains(answer_id));
    }
    assert_eq!(client.get(&source.id).await.unwrap(), running);
    service.close().await.unwrap();
}

#[tokio::test]
async fn temporary_investigation_promotes_in_place_and_stays_busy_until_saved() {
    let workspace = directory();
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let provider = FakeProvider::new(vec![
        response(vec![call("pending"), ProviderEvent::Done]),
        held_answer(entered.clone(), release.clone()),
    ]);
    let (service, client, source, store) = fork_fixture(workspace.path(), provider.clone()).await;
    let source_path = format!("/v1/conversations/{}", source.id);
    client
        .call("PATCH", &source_path, Some(json!({"askTools":["change"]})))
        .await
        .unwrap();
    client.submit(&source.id, "Source work").await.unwrap();
    let before = tokio::time::timeout(std::time::Duration::from_secs(3), async {
        loop {
            let snapshot = client.get(&source.id).await.unwrap();
            if snapshot.approval.is_some() {
                break snapshot;
            }
        }
    })
    .await
    .unwrap();
    let response = reqwest::Client::builder()
        .no_proxy()
        .build()
        .unwrap()
        .post(format!("http://{}{source_path}/fork", service.address))
        .bearer_auth(API_TOKEN)
        .json(&json!({
            "model":"fork-model", "systemPrompt":"fork prompt", "effort":"high",
            "disabledTools":[], "askTools":[],
            "investigation":{"quote":"passage", "query":"why?", "temporary":true}
        }))
        .timeout(std::time::Duration::from_secs(3))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 201);
    let fork: ConversationSnapshot = response.json().await.unwrap();
    let path = format!("/v1/conversations/{}", fork.id);
    let op = fork.operation.as_ref().unwrap();
    assert!(fork.metadata.temporary);
    assert_eq!(op.state, OperationState::Running);
    assert_eq!(fork.messages[0], before.messages[0]);
    assert!(fork.approval.is_none());
    assert!(matches!(&fork.messages[1], Message::Assistant { calls, .. } if calls.is_empty()));
    assert_eq!(
        fork.messages[2].text(),
        "Selected text:\npassage\n\nQuestion:\nwhy?"
    );
    assert_eq!(client.list().await.unwrap().as_array().unwrap().len(), 1);
    let saved = store
        .load()
        .await
        .unwrap()
        .into_iter()
        .find(|r| r.id == fork.id)
        .unwrap();
    assert!(saved.metadata.temporary);
    assert_eq!(saved.operation, fork.operation);
    assert_eq!(saved.messages, fork.messages);
    tokio::time::timeout(std::time::Duration::from_secs(3), entered.cancelled())
        .await
        .unwrap();
    {
        let requests = provider.requests.lock().unwrap();
        let r = &requests[1];
        assert_eq!(r.model, "fork-model");
        assert_eq!(r.effort.as_deref(), Some("high"));
        assert!(r.instructions.contains("fork prompt"));
        assert_eq!(
            r.tools.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(),
            ["fetch_content"]
        );
        assert_eq!(r.messages.len(), 3);
        assert!(
            matches!(&r.messages[1], ContextMessage::Assistant { calls, .. } if calls.is_empty())
        );
        let ContextMessage::User { text } = &r.messages[2] else {
            panic!()
        };
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(text).unwrap(),
            json!({"quote":"passage","query":"why?"})
        );
    }
    let promoted: ConversationSnapshot = serde_json::from_value(
        client
            .call("POST", &format!("{path}/promote"), Some(json!({})))
            .await
            .unwrap(),
    )
    .unwrap();
    assert!(!promoted.metadata.temporary);
    assert_eq!(promoted.id, fork.id);
    assert_eq!(promoted.operation, fork.operation);
    assert_eq!(promoted.messages, fork.messages);
    assert_eq!(
        client.steer(&fork.id, &op.id, "no").await,
        Err(Error::Api(409))
    );
    assert_eq!(
        client
            .call("DELETE", &format!("{path}/temporary"), None)
            .await,
        Err(Error::Api(409))
    );
    let gate = store.gate(Write::Record);
    release.cancel();
    gated_store::entered(&gate).await;
    assert_eq!(
        client.get(&fork.id).await.unwrap().operation,
        fork.operation
    );
    assert_eq!(
        client.submit(&fork.id, "too early").await,
        Err(Error::Api(409))
    );
    gate.release.cancel();
    settled(&client, &fork.id).await;
    let done = client.get(&fork.id).await.unwrap();
    assert_eq!(done.operation.as_ref().unwrap().id, op.id);
    assert_eq!(done.operation.unwrap().state, OperationState::Completed);
    assert_eq!(done.messages[..3], fork.messages);
    assert_eq!(done.messages[3].text(), "Before after");
    assert_eq!(client.get(&source.id).await.unwrap(), before);
    assert_eq!(provider.count(), 2);
    service.close().await.unwrap();
}

#[tokio::test]
async fn temporary_investigations_share_capacity_and_cancel_on_discard_or_shutdown() {
    let workspace = directory();
    let first = CancellationToken::new();
    let second = CancellationToken::new();
    let provider = FakeProvider::new(vec![
        waiting(first.clone()),
        waiting(second.clone()),
        response(vec![call("forbidden"), ProviderEvent::Done]),
    ]);
    let (service, client, source, store) = fork_fixture(workspace.path(), provider.clone()).await;
    let path = format!("/v1/conversations/{}", source.id);
    let route = format!("{path}/fork");
    let create = || {
        client.call(
            "POST",
            &route,
            Some(json!({"investigation":{"quote":"x","query":"y","temporary":true}})),
        )
    };
    let a: ConversationSnapshot = serde_json::from_value(create().await.unwrap()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), first.cancelled())
        .await
        .unwrap();
    create().await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(3), second.cancelled())
        .await
        .unwrap();
    let tokens: Vec<_> = provider
        .requests
        .lock()
        .unwrap()
        .iter()
        .map(|r| r.cancel.clone())
        .collect();
    assert_eq!(create().await, Err(Error::Api(503)));
    assert_eq!(
        client
            .call(
                "POST",
                &format!("{path}/investigate"),
                Some(json!({"quote":"x","query":"y"}))
            )
            .await,
        Err(Error::Api(503))
    );
    assert_eq!(store.load().await.unwrap().len(), 3);
    client
        .call(
            "DELETE",
            &format!("/v1/conversations/{}/temporary", a.id),
            None,
        )
        .await
        .unwrap();
    assert!(tokens[0].is_cancelled());
    assert!(!tokens[1].is_cancelled());
    assert_eq!(client.get(&a.id).await, Err(Error::Api(404)));
    assert_eq!(store.load().await.unwrap().len(), 2);
    // An ordinary action is rejected without execution, a partial reply, or retry.
    let denied: ConversationSnapshot = serde_json::from_value(create().await.unwrap()).unwrap();
    settled(&client, &denied.id).await;
    let failed = client.get(&denied.id).await.unwrap();
    assert_eq!(failed.operation.unwrap().state, OperationState::Failed);
    assert_eq!(failed.messages.len(), 1);
    assert_eq!(provider.count(), 3);
    assert_eq!(client.get(&source.id).await.unwrap(), source);
    tokio::time::timeout(std::time::Duration::from_secs(3), service.close())
        .await
        .unwrap()
        .unwrap();
    assert!(tokens[1].is_cancelled());
}

#[tokio::test]
async fn investigation_fork_of_empty_source_accepts_exact_utf8_limits() {
    let workspace = directory();
    fs::write(
        workspace.path().join("AGENTS.md"),
        "Fork project instructions",
    )
    .unwrap();
    let provider = FakeProvider::new(vec![]);
    let (service, client, source, store) = fork_fixture(workspace.path(), provider.clone()).await;
    let route = format!("/v1/conversations/{}/fork", source.id);
    let (quote, query, answer) = ("🌱".repeat(4096), "🌱".repeat(1024), "🌱".repeat(8192));
    for invalid in [
        json!(null),
        json!(["quote", "query", "answer"]),
        json!({"quote":"q", "query":"q"}),
        json!({"quote":"q", "query":"q", "temporary":false}),
        json!({"quote":"q", "query":"q", "temporary":true, "answer":"a"}),
        json!({"quote":"q", "query":"q", "temporary":true, "answer":null}),
        json!({"quote":"q", "query":"q", "temporary":true, "requestId":new_id()}),
        json!({"quote":"q", "query":" ", "temporary":true}),
        json!({"quote":format!("{quote}a"), "query":"q", "temporary":true}),
        json!({"quote":"q", "query":"q", "answer":"a", "referencedResults":[]}),
        json!({"quote":" ", "query":"q", "answer":"a"}),
        json!({"quote":"q", "query":"\0", "answer":"a"}),
        json!({"quote":"q", "query":"q", "answer":" \n"}),
        json!({"quote":"q", "query":"q", "answer":"a\0"}),
        json!({"quote":format!("{quote}a"), "query":"q", "answer":"a"}),
        json!({"quote":"q", "query":format!("{query}a"), "answer":"a"}),
        json!({"quote":"q", "query":"q", "answer":format!("{answer}a")}),
    ] {
        assert_eq!(
            client
                .call("POST", &route, Some(json!({"investigation":invalid})))
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    assert_eq!(store.load().await.unwrap().len(), 1);
    let fork: ConversationSnapshot = serde_json::from_value(
        client
            .call(
                "POST",
                &route,
                Some(json!({
                    "investigation": {"quote":quote, "query":query, "answer":answer}
                })),
            )
            .await
            .unwrap(),
    )
    .unwrap();
    assert_eq!(fork.messages.len(), 2);
    assert_eq!(fork.messages[1].text(), answer);
    assert!(fork.configuration.instructions_frozen);
    assert_eq!(
        fork.configuration.workspace_instructions.as_deref(),
        Some("Fork project instructions")
    );
    assert_eq!(client.get(&source.id).await.unwrap(), source);
    assert_eq!(provider.count(), 0);
    service.close().await.unwrap();
}

#[tokio::test]
async fn fork_distinguishes_omission_from_null_and_rejects_invalid_overrides_without_creation() {
    let workspace = directory();
    let (service, client, source, store) =
        fork_fixture(workspace.path(), FakeProvider::new(vec![])).await;
    let route = format!("/v1/conversations/{}/fork", source.id);
    let before = client.list().await.unwrap();
    for invalid in [
        json!({"model": null}),
        json!({"systemPrompt": null}),
        json!({"disabledTools": null}),
        json!({"disabledTools": ["not-in-the-catalog"]}),
        json!({"askTools": null}),
        json!({"askTools": ["not-in-the-catalog"]}),
        json!({"autoApprove": true}),
        json!(["fork-model"]),
        json!({"model": "fork-model", "effort": "not valid"}),
    ] {
        assert_eq!(
            client
                .call("POST", &route, Some(invalid))
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    assert_eq!(client.list().await.unwrap(), before);
    assert_eq!(store.load().await.unwrap().len(), 1);

    for (body, effort, search_model) in [
        (json!({}), Some("low"), Some("source-search")),
        (json!({"effort": null}), None, Some("source-search")),
        (json!({"searchModel": null}), Some("low"), None),
    ] {
        let fork: ConversationSnapshot =
            serde_json::from_value(client.call("POST", &route, Some(body)).await.unwrap()).unwrap();
        let mut expected = source.configuration.settings.clone();
        expected.effort = effort.map(str::to_owned);
        expected.search_model = search_model.map(str::to_owned);
        assert_eq!(fork.configuration.settings, expected);
        assert_eq!(fork.model, source.model);
        assert_eq!(fork.metadata.disabled_tools, source.metadata.disabled_tools);
    }
    assert_eq!(client.get(&source.id).await.unwrap(), source);
    service.close().await.unwrap();
}

#[tokio::test]
async fn busy_sessions_allow_rename_and_fork_but_reject_model_changes() {
    let entered = CancellationToken::new();
    let signal = entered.clone();
    let p = FakeProvider::new(vec![script(move |request| {
        Box::pin(async_stream::try_stream! {
            yield ProviderEvent::Text("Partial answer".into());
            signal.cancel();
            request.cancel.cancelled().await;
            Err(Error::Cancelled)?;
        })
    })]);
    let manager = Arc::new(AgentManager::default());
    let c = manager.create(options(p.clone(), vec![])).await.unwrap();
    let run = c.submit("work".into()).unwrap();
    entered.cancelled().await;
    let before = c.snapshot();
    let renamed = manager.rename(&c.id, "rename".into()).await.unwrap();
    assert_eq!(renamed.metadata.title.as_deref(), Some("rename"));
    assert!(renamed.metadata.manually_named);
    assert_eq!(renamed.messages, before.messages);
    assert_eq!(renamed.operation, before.operation);
    assert!(c.busy());
    assert_eq!(
        manager
            .select_model(&c.id, "other".into())
            .await
            .unwrap_err(),
        Error::Busy
    );
    c.steer(&run.operation_id, "queued input".into()).unwrap();
    let source = c.snapshot();
    let fork = tokio::time::timeout(
        std::time::Duration::from_secs(2),
        manager.fork(&c.id, p.clone(), vec![]),
    )
    .await
    .unwrap()
    .unwrap();
    let snapshot = fork.snapshot();
    assert_eq!(snapshot.messages, source.messages[..1]);
    assert!(snapshot.pending_input.is_empty());
    assert!(!snapshot.operation.unwrap().state.active());
    assert_eq!(c.snapshot(), source);
    assert!(c.busy());
    c.cancel(&run.operation_id);
    complete(run).await;
    let idle_fork = manager.fork(&c.id, p, vec![]).await.unwrap();
    assert!(idle_fork.snapshot().pending_input.is_empty());
    manager.close().await.unwrap();
}

#[tokio::test]
async fn fork_during_execution_keeps_finished_calls_and_continues_independently() {
    let entered = CancellationToken::new();
    let blocked = entered.clone();
    let tools = vec![tool(None, move |context| {
        let entered = blocked.clone();
        async move {
            if context.call_id == "second" {
                entered.cancel();
                context.cancel.cancelled().await;
                return Err(Error::Cancelled);
            }
            Ok("finished first tool".into())
        }
    })];
    let p = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::Text("Completed tool request".into()),
            call("first"),
            call("second"),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let manager = AgentManager::open(store, |_| (p.clone(), tools.clone()))
        .await
        .unwrap();
    let c = manager
        .create(options(p.clone(), tools.clone()))
        .await
        .unwrap();
    let run = c.submit("work".into()).unwrap();
    entered.cancelled().await;
    let source = c.snapshot();
    let fork = tokio::time::timeout(
        std::time::Duration::from_secs(2),
        manager.fork(&c.id, p.clone(), tools.clone()),
    )
    .await
    .unwrap()
    .unwrap();
    fork.record().validate().unwrap();
    let snapshot = fork.snapshot();
    assert_eq!(snapshot.messages.len(), 3);
    assert!(
        matches!(&snapshot.messages[1], Message::Assistant { calls, .. }
        if calls.len() == 1 && calls[0].id == "first")
    );
    assert_eq!(snapshot.messages[2], source.messages[2]);
    assert!(snapshot.active_tool_call_id.is_none());
    assert_eq!(
        snapshot.operation.unwrap().state,
        OperationState::Interrupted
    );
    assert_eq!(
        complete(fork.submit("Continue fork".into()).unwrap())
            .await
            .state,
        OperationState::Completed
    );
    assert_eq!(source, c.snapshot());
    assert!(c.busy());
    c.cancel(&run.operation_id);
    complete(run).await;
    let idle = manager.fork(&c.id, p, tools).await.unwrap();
    assert_eq!(idle.snapshot().messages, c.snapshot().messages);
    manager.close().await.unwrap();
}

#[tokio::test]
async fn fork_during_approval_does_not_copy_or_resolve_the_live_action() {
    let tools = vec![tool(Some("Confirm"), |_| async {
        panic!("must not execute")
    })];
    let p = FakeProvider::new(vec![response(vec![call("pending"), ProviderEvent::Done])]);
    let manager = Arc::new(AgentManager::default());
    let c = manager
        .create(options(p.clone(), tools.clone()))
        .await
        .unwrap();
    let run = c.submit("work".into()).unwrap();
    let pending = approval(&c).await;
    let fork = manager.fork(&c.id, p, tools).await.unwrap();
    assert_eq!(
        fork.record().tool_availability,
        c.record().tool_availability
    );
    assert!(fork.record().tool_availability.is_empty());
    fork.record().validate().unwrap();
    let snapshot = fork.snapshot();
    assert!(snapshot.approval.is_none());
    assert!(matches!(&snapshot.messages[1], Message::Assistant { calls, .. } if calls.is_empty()));
    assert_eq!(c.snapshot().approval.unwrap().id, pending.id);
    c.cancel(&run.operation_id);
    complete(run).await;
    manager.close().await.unwrap();
}

#[tokio::test]
async fn library_corruption_or_symlink_fails_closed_without_overwriting_data() {
    for linked in [false, true] {
        let root = directory();
        let path = root.path().join("library.json");
        if linked {
            std::os::unix::fs::symlink("missing", &path).unwrap();
        } else {
            fs::write(&path, b"not json").unwrap();
        }
        let store = JsonConversationStore::open(root.path()).await.unwrap();
        assert!(
            AgentManager::open(store, |_| (FakeProvider::new(vec![]), vec![]))
                .await
                .is_err()
        );
        if linked {
            assert!(fs::symlink_metadata(path).unwrap().file_type().is_symlink());
        } else {
            assert_eq!(fs::read(path).unwrap(), b"not json");
        }
    }
}
