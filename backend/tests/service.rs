use support::client::AgentClient;
mod support;
use exec_agent::{Error, core::*, manager::AgentManager, service::*};
use futures_util::{StreamExt, stream::BoxStream};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use support::*;
use tokio_util::sync::CancellationToken;
struct Fixture {
    root: tempfile::TempDir,
    service: Service,
    client: AgentClient,
}
async fn setup(provider: Arc<dyn ChatProvider>, tools: Vec<Arc<dyn Tool>>) -> Fixture {
    let root = directory();
    let service = start_service(ServiceOptions {
        access: support::http_access(),
        manager: Arc::new(AgentManager::default()),
        provider,
        tools,
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    Fixture {
        root,
        service,
        client,
    }
}
async fn until_api(
    client: &AgentClient,
    id: &str,
    predicate: impl Fn(&ConversationSnapshot) -> bool,
) -> ConversationSnapshot {
    until_api_for(client, id, Duration::from_secs(5), predicate).await
}
async fn until_api_for(
    client: &AgentClient,
    id: &str,
    timeout: Duration,
    predicate: impl Fn(&ConversationSnapshot) -> bool,
) -> ConversationSnapshot {
    let mut events = client.events(id, CancellationToken::new());
    tokio::time::timeout(timeout, async {
        while let Some(frame) = events.next().await {
            match frame.unwrap() {
                ServiceEvent::Snapshot { snapshot }
                | ServiceEvent::Runtime {
                    snapshot: Some(snapshot),
                    ..
                } if predicate(&snapshot) => return snapshot,
                _ => {}
            }
        }
        panic!("Missing expected snapshot")
    })
    .await
    .unwrap()
}
async fn terminal(client: &AgentClient, id: &str) -> ConversationSnapshot {
    until_api(client, id, |s| {
        s.operation.as_ref().is_some_and(|o| !o.state.active())
    })
    .await
}
fn snapshot(frame: ServiceEvent) -> Option<ConversationSnapshot> {
    match frame {
        ServiceEvent::Snapshot { snapshot }
        | ServiceEvent::Runtime {
            snapshot: Some(snapshot),
            ..
        } => Some(snapshot),
        _ => None,
    }
}
#[tokio::test]
async fn workspace_updates_validate_paths_and_publish_snapshots_even_with_history() {
    let f = setup(FakeProvider::new(vec![answer()]), vec![]).await;
    let target = directory();
    let c = f
        .client
        .create("fake", f.root.path().to_str().unwrap())
        .await
        .unwrap();
    let path = format!("/v1/conversations/{}/workspace", c.id);
    let file = f.root.path().join("not-a-directory");
    fs::write(&file, "text").unwrap();
    for body in [
        json!({"workspace":"relative"}),
        json!({"workspace":file}),
        json!({"workspace":f.root.path().join("missing")}),
        json!({"workspace":"/a\u{0000}b"}),
        json!({"workspace":format!("/{}", "x".repeat(4096))}),
        json!({"workspace":target.path(), "unexpected":true}),
        json!({}),
    ] {
        assert_eq!(
            f.client.call("PUT", &path, Some(body)).await.unwrap_err(),
            Error::Api(400)
        );
    }
    let mut events = f.client.events(&c.id, CancellationToken::new());
    events.next().await.unwrap().unwrap();
    let body = json!({"workspace":target.path().join(".")});
    let updated = f
        .client
        .call("PUT", &path, Some(body.clone()))
        .await
        .unwrap();
    let canonical = fs::canonicalize(target.path()).unwrap();
    assert_eq!(updated["workspace"], canonical.to_str().unwrap());
    assert_eq!(updated["configuration"]["instructionsFrozen"], false);
    assert_eq!(updated["canChangeWorkspace"], true);
    let published = tokio::time::timeout(Duration::from_secs(5), events.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(
        snapshot(published).unwrap().workspace,
        canonical.to_str().unwrap()
    );
    f.client.submit(&c.id, "first").await.unwrap();
    let done = terminal(&f.client, &c.id).await;
    fs::write(target.path().join("AGENTS.md"), "reloaded guide").unwrap();
    let updated = f.client.call("PUT", &path, Some(body)).await.unwrap();
    assert_eq!(
        updated["configuration"]["workspaceInstructions"],
        "reloaded guide"
    );
    assert_eq!(updated["messages"], json!(done.messages));
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn workspace_updates_allow_active_failed_and_interrupted_turns() {
    for cancel in [false, true] {
        let entered = CancellationToken::new();
        let ready = entered.clone();
        let release = CancellationToken::new();
        let held = release.clone();
        let provider = FakeProvider::new(vec![script(move |request| {
            let ready = ready.clone();
            let held = held.clone();
            Box::pin(futures_util::stream::once(async move {
                ready.cancel();
                tokio::select! {
                    biased;
                    _ = request.cancel.cancelled() => Err(Error::Cancelled),
                    _ = held.cancelled() => Err(Error::Provider(exec_agent::ProviderFailure::Request)),
                }
            }))
        })]);
        let f = setup(provider.clone(), vec![]).await;
        let c = f
            .client
            .create("fake", f.root.path().to_str().unwrap())
            .await
            .unwrap();
        assert!(c.can_change_workspace);
        let path = format!("/v1/conversations/{}/workspace", c.id);
        let target = directory();
        let body = json!({"workspace":target.path()});
        let operation = f.client.submit(&c.id, "first").await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
            .await
            .unwrap();
        let active = f
            .client
            .call("GET", &format!("/v1/conversations/{}", c.id), None)
            .await
            .unwrap();
        assert_eq!(active["canChangeWorkspace"], true);
        let changed = f.client.call("PUT", &path, Some(body)).await.unwrap();
        assert_eq!(changed["operation"], active["operation"]);
        assert_ne!(changed["workspace"], active["workspace"]);
        if cancel {
            f.client.cancel(&c.id, &operation).await.unwrap();
        } else {
            release.cancel();
        }
        let finished = terminal(&f.client, &c.id).await;
        assert!(finished.can_change_workspace);
        assert_eq!(
            finished.operation.unwrap().state,
            if cancel {
                OperationState::Interrupted
            } else {
                OperationState::Failed
            }
        );
        f.client
            .call("PUT", &path, Some(json!({"workspace":f.root.path()})))
            .await
            .unwrap();
        assert_eq!(provider.count(), 1);
        f.service.close().await.unwrap();
    }
}

#[tokio::test]
async fn workspace_switch_expires_pending_approval_and_requires_a_fresh_decision() {
    let provider = FakeProvider::new(vec![
        response(vec![call("old"), ProviderEvent::Done]),
        response(vec![call("new"), ProviderEvent::Done]),
        answer(),
    ]);
    let action = tool(
        Some("change"),
        |context| async move { Ok(context.workspace) },
    );
    let f = setup(provider, vec![action]).await;
    let target = directory();
    let c = f
        .client
        .create_with_settings(
            "fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    f.client.submit(&c.id, "act").await.unwrap();
    let pending = until_api(&f.client, &c.id, |s| s.approval.is_some()).await;
    assert!(pending.can_change_workspace);
    let old = pending.approval.unwrap();
    let path = format!("/v1/conversations/{}/workspace", c.id);
    let changed = f
        .client
        .call("PUT", &path, Some(json!({"workspace":target.path()})))
        .await
        .unwrap();
    assert_eq!(
        f.client
            .approve(&c.id, &old.operation_id, &old.id, true)
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    let fresh = until_api(&f.client, &c.id, |s| s.approval.is_some())
        .await
        .approval
        .unwrap();
    assert_eq!(fresh.call.id, "new");
    assert_eq!(fresh.workspace, changed["workspace"]);
    f.client
        .approve(&c.id, &fresh.operation_id, &fresh.id, true)
        .await
        .unwrap();
    let done = terminal(&f.client, &c.id).await;
    tool_result(&done, "old", ToolOutcome::NotExecuted);
    tool_result(&done, "new", ToolOutcome::Completed);
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn sync_pages_overlap_the_latest_message_and_reset_on_stale_prefix() {
    let f = setup(FakeProvider::new(vec![answer(), answer()]), vec![]).await;
    let c = f
        .client
        .create("fake", f.root.path().to_str().unwrap())
        .await
        .unwrap();
    let path = format!("/v1/conversations/{}/sync", c.id);
    let empty = f.client.call("GET", &path, None).await.unwrap();
    assert_eq!(empty["total"], 0);
    f.client.submit(&c.id, "first").await.unwrap();
    let first = terminal(&f.client, &c.id).await;
    let page = f.client.call("GET", &path, None).await.unwrap();
    assert_eq!(page["total"], first.messages.len());
    let anchor = first.messages.last().unwrap().id();
    let proof = page["prefix"].as_str().unwrap();
    let current = f
        .client
        .call(
            "GET",
            &format!("{path}?after={anchor}&prefix={proof}"),
            None,
        )
        .await
        .unwrap();
    assert_eq!(current["reset"], false);
    assert_eq!(current["snapshot"]["messages"].as_array().unwrap().len(), 1);
    f.client.submit(&c.id, "second").await.unwrap();
    let second = terminal(&f.client, &c.id).await;
    let delta = f
        .client
        .call(
            "GET",
            &format!("{path}?after={anchor}&prefix={proof}"),
            None,
        )
        .await
        .unwrap();
    assert_eq!(
        delta["snapshot"]["messages"].as_array().unwrap().len(),
        second.messages.len() - first.messages.len() + 1
    );
    assert_eq!(delta["reset"], false);
    let stale = f
        .client
        .call(
            "GET",
            &format!("{path}?after={anchor}&prefix={}", "0".repeat(64)),
            None,
        )
        .await
        .unwrap();
    assert_eq!(stale["reset"], true);
    assert_eq!(stale["total"], second.messages.len());
    let before = f
        .client
        .call("GET", &format!("{path}?before={anchor}"), None)
        .await
        .unwrap();
    assert_eq!(
        before["snapshot"]["messages"].as_array().unwrap().len(),
        first.messages.len() - 1
    );
    assert_eq!(
        f.client
            .call("GET", &format!("{path}?after={anchor}&prefix=no"), None)
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn sync_loads_older_pages_without_resending_the_entire_history() {
    let f = setup(
        FakeProvider::new((0..33).map(|_| answer()).collect()),
        vec![],
    )
    .await;
    let c = f
        .client
        .create("fake", f.root.path().to_str().unwrap())
        .await
        .unwrap();
    let path = format!("/v1/conversations/{}/sync", c.id);
    for _ in 0..33 {
        f.client.submit(&c.id, "next").await.unwrap();
        terminal(&f.client, &c.id).await;
    }
    let full = f.client.get(&c.id).await.unwrap();
    let latest = f.client.call("GET", &path, None).await.unwrap();
    assert_eq!(latest["offset"], 34);
    assert_eq!(latest["total"], 66);
    assert_eq!(latest["reset"], true);
    assert_eq!(latest["snapshot"]["messages"].as_array().unwrap().len(), 32);
    assert_eq!(
        latest["snapshot"]["messages"][0]["id"],
        full.messages[34].id()
    );
    let mut anchor = latest["snapshot"]["messages"][0]["id"]
        .as_str()
        .unwrap()
        .to_owned();
    for (offset, count) in [(2, 32), (0, 2), (0, 0)] {
        let older = f
            .client
            .call("GET", &format!("{path}?before={anchor}"), None)
            .await
            .unwrap();
        assert_eq!(older["offset"], offset);
        assert_eq!(older["total"], 66);
        assert_eq!(older["reset"], false);
        let messages = older["snapshot"]["messages"].as_array().unwrap();
        assert_eq!(messages.len(), count);
        for (message, expected) in messages.iter().zip(&full.messages[offset..offset + count]) {
            assert_eq!(message["id"], expected.id());
        }
        if count > 0 {
            anchor = messages[0]["id"].as_str().unwrap().to_owned();
        }
    }
    let tail = full.messages.last().unwrap().id();
    let missing = new_id();
    for query in [
        format!("after={tail}&prefix={}", "0".repeat(64)),
        format!(
            "after={anchor}&prefix={}",
            latest["prefix"].as_str().unwrap()
        ),
        format!(
            "after={missing}&prefix={}",
            latest["prefix"].as_str().unwrap()
        ),
    ] {
        let reset = f
            .client
            .call("GET", &format!("{path}?{query}"), None)
            .await
            .unwrap();
        assert_eq!(reset, latest);
    }
    assert_eq!(
        f.client
            .call("GET", &format!("{path}?before={missing}"), None)
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn api_default_auto_and_durable_settings_updates_reconcile_observers() {
    let root = directory();
    let p = FakeProvider::new(vec![answer()]);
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
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create("fake", root.path().to_str().unwrap())
        .await
        .unwrap();
    assert!(c.configuration.settings.auto_approve);
    let mut events = client.events(&c.id, CancellationToken::new());
    events.next().await.unwrap().unwrap();
    let settings = SessionSettings {
        auto_approve: false,
        system_prompt: "Use concise answers".into(),
        effort: None,
        search_model: None,
    };
    let updated = client
        .update_settings(&c.id, settings.clone())
        .await
        .unwrap();
    let frame = tokio::time::timeout(Duration::from_secs(3), events.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(snapshot(frame).unwrap(), updated);
    drop(events);
    for invalid in [
        json!({"autoApprove":true}),
        json!({"autoApprove":true,"systemPrompt":"", "extra":true}),
        json!({"autoApprove":false,"systemPrompt":"x".repeat(INSTRUCTION_LIMIT + 1)}),
    ] {
        assert_eq!(
            client
                .call(
                    "PUT",
                    &format!("/v1/conversations/{}/settings", c.id),
                    Some(invalid)
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    service.close().await.unwrap();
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
    assert_eq!(
        client.get(&c.id).await.unwrap().configuration.settings,
        settings
    );
    client.submit(&c.id, "hello").await.unwrap();
    terminal(&client, &c.id).await;
    assert!(
        p.requests.lock().unwrap()[0]
            .instructions
            .contains("Use concise answers")
    );
    service.close().await.unwrap();
}

#[tokio::test]
async fn api_auto_approve_has_a_strict_body_and_keeps_full_settings_idle_only() {
    let entered = CancellationToken::new();
    let f = setup(FakeProvider::new(vec![waiting(entered.clone())]), vec![]).await;
    let mut settings = SessionSettings {
        system_prompt: "Keep these instructions".into(),
        ..SessionSettings::default()
    };
    let c = f
        .client
        .create_with_settings("fake", f.root.path().to_str().unwrap(), settings.clone())
        .await
        .unwrap();
    let operation = f.client.submit(&c.id, "Act").await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();

    let path = format!("/v1/conversations/{}/auto-approve", c.id);
    for invalid in [
        json!({}),
        json!({"autoApprove": "false"}),
        json!({"autoApprove": false, "systemPrompt": "replace"}),
    ] {
        assert_eq!(
            f.client
                .call("PUT", &path, Some(invalid))
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    assert_eq!(
        f.client
            .update_settings(&c.id, SessionSettings::default())
            .await
            .unwrap_err(),
        Error::Api(409)
    );

    let response = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap()
        .put(format!("http://{}{path}", f.service.address))
        .bearer_auth(support::API_TOKEN)
        .json(&json!({"autoApprove": false}))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), reqwest::StatusCode::OK);
    assert_eq!(
        response.json::<Value>().await.unwrap(),
        json!({"autoApprove": false})
    );
    settings.auto_approve = false;
    assert_eq!(
        f.client.get(&c.id).await.unwrap().configuration.settings,
        settings
    );

    f.client.cancel(&c.id, &operation).await.unwrap();
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn api_delete_is_durable_and_does_not_repeat() {
    let root = directory();
    let provider = FakeProvider::new(vec![]);
    let service = start_persistent_service(
        root.path(),
        provider.clone(),
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let conversation = client
        .create_with_settings(
            "fake",
            root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    client.delete(&conversation.id).await.unwrap();
    assert_eq!(
        client.get(&conversation.id).await.unwrap_err(),
        Error::Api(404)
    );
    assert_eq!(
        client.delete(&conversation.id).await.unwrap_err(),
        Error::Api(404)
    );
    service.close().await.unwrap();
    let service = start_persistent_service(
        root.path(),
        provider,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    assert_eq!(client.list().await.unwrap(), json!([]));
    service.close().await.unwrap();
}

#[path = "service/sites.rs"]
mod sites;

const SESSION: Option<&str> = Some("session");
fn file_call(id: &str, name: &str, scope: Option<&str>, mut args: Value) -> ProviderEvent {
    if let Some(scope) = scope {
        let base = if scope == "session" {
            "$SESSION"
        } else {
            "$WORKSPACE"
        };
        args["path"] = json!(format!("{base}/{}", args["path"].as_str().unwrap()));
    }
    ProviderEvent::ToolCall(ToolCall {
        id: id.into(),
        name: name.into(),
        arguments: args.as_object().unwrap().clone(),
    })
}
fn edit(
    id: &str,
    scope: Option<&str>,
    path: &str,
    _rev: &str,
    old: &str,
    new: &str,
) -> ProviderEvent {
    file_call(
        id,
        "edit_file",
        scope,
        json!({"path":path,"old_text":old,"new_text":new}),
    )
}
fn read(id: &str, scope: Option<&str>, path: &str) -> ProviderEvent {
    file_call(
        id,
        "read_file",
        scope,
        json!({"path":path,"start_line":1,"end_line":1}),
    )
}
fn tool_result<'a>(
    s: &'a ConversationSnapshot,
    id: &str,
    expected: ToolOutcome,
) -> (&'a str, Value) {
    s.messages
        .iter()
        .find_map(|m| match m {
            Message::Tool {
                call_id,
                text,
                details,
                outcome,
                ..
            } if call_id == id => {
                assert_eq!(*outcome, expected, "{id}: {text}");
                Some((text.as_str(), serde_json::to_value(details).unwrap()))
            }
            _ => None,
        })
        .unwrap_or_else(|| panic!("missing tool result: {id}"))
}
async fn file_service(
    profile: &std::path::Path,
    provider: Arc<dyn ChatProvider>,
    workspace_tools: bool,
) -> (Service, AgentClient) {
    let service = start_persistent_service(
        profile,
        provider,
        workspace_tools,
        "127.0.0.1:0".parse().unwrap(),
        http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    (service, client)
}
#[tokio::test]
async fn null_workspace_can_be_replaced_before_first_turn() {
    let f = setup(
        FakeProvider::new(vec![]),
        exec_agent::tools::create_workspace_tools(),
    )
    .await;
    for invalid in [json!(""), json!(" "), json!(false)] {
        assert_eq!(
            f.client
                .call(
                    "POST",
                    "/v1/conversations",
                    Some(json!({"model":"fake","workspace":invalid}))
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    let s = f
        .client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({"model":"fake","workspace":null})),
        )
        .await
        .unwrap();
    assert_eq!(s.get("workspace"), Some(&Value::Null));
    assert_eq!(s["canChangeWorkspace"], true);
    let path = format!("/v1/conversations/{}/workspace", s["id"].as_str().unwrap());
    let preview = json!({"conversationID":s["id"],"model":"fake","names":["shell","read_file","edit_file","list_files","search_text"]});
    for available in [false, true] {
        let tools = f
            .client
            .call("POST", "/v1/tools/availability", Some(preview.clone()))
            .await
            .unwrap();
        for name in preview["names"].as_array().unwrap() {
            assert_eq!(tools[name.as_str().unwrap()]["available"], true, "{name}");
        }
        if !available {
            assert_eq!(
                f.client
                    .call("PUT", &path, Some(json!({"workspace":null})))
                    .await
                    .unwrap_err(),
                Error::Api(400)
            );
            f.client
                .call("PUT", &path, Some(json!({"workspace":f.root.path()})))
                .await
                .unwrap();
        }
    }
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn null_workspace_preserves_only_private_files_across_fork_and_restart() {
    use ToolOutcome::{Completed, Failed};
    let profile = directory();
    let provider = FakeProvider::new(vec![
        response(vec![
            file_call("list", "list_files", None, json!({"path":"."})),
            read("implicit", None, "notes.txt"),
            edit("local", Some("workspace"), "notes.txt", "new", "", "local"),
            edit("private", SESSION, "notes.txt", "new", "", "private"),
            file_call(
                "child",
                "delegate",
                None,
                json!({"task":"Review the request", "title":"Request review"}),
            ),
            ProviderEvent::Done,
        ]),
        answer(),
        answer(),
        response(vec![
            read("read", SESSION, "notes.txt"),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider.clone(), true).await;
    let settings = SessionSettings {
        auto_approve: false,
        ..Default::default()
    };
    let s = client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({"model":"fake","workspace":null,"settings":settings,"disabledTools":[]})),
        )
        .await
        .unwrap();
    let id = s["id"].as_str().unwrap();
    assert_eq!(
        client.list().await.unwrap()[0].get("workspace"),
        Some(&Value::Null)
    );
    client.submit(id, "save").await.unwrap();
    let pending = until_api(&client, id, |s| s.approval.is_some()).await;
    let a = pending.approval.unwrap();
    assert_eq!(a.call.id, "private");
    assert_eq!(
        serde_json::to_value(&a).unwrap().get("workspace"),
        Some(&Value::Null)
    );
    client
        .approve(id, &a.operation_id, &a.id, true)
        .await
        .unwrap();
    let done = terminal(&client, id).await;
    assert!(done.configuration.instructions_frozen);
    assert_eq!(done.configuration.workspace_instructions, None);
    tool_result(&done, "list", Completed);
    tool_result(&done, "implicit", Failed);
    tool_result(&done, "local", Failed);
    tool_result(&done, "private", Completed);
    tool_result(&done, "child", Completed);
    for request in provider.requests.lock().unwrap().iter() {
        assert!(request.instructions.contains("$SESSION"));
        for name in [
            "read_file",
            "edit_file",
            "list_files",
            "search_text",
            "shell",
        ] {
            assert!(request.tools.iter().any(|t| t.name == name));
        }
    }
    let fork = client.fork(id).await.unwrap();
    service.close().await.unwrap();
    let (service, client) = file_service(profile.path(), provider, true).await;
    let path = format!("/v1/conversations/{}", fork.id);
    let restored = client.call("GET", &path, None).await.unwrap();
    assert_eq!(restored.get("workspace"), Some(&Value::Null));
    assert_eq!(
        client
            .call(
                "POST",
                &format!("{path}/markdown-image"),
                Some(json!({"source":"plot.png"}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    let target = directory();
    client
        .call(
            "PUT",
            &format!("{path}/workspace"),
            Some(json!({"workspace":target.path()})),
        )
        .await
        .unwrap();
    client.submit(&fork.id, "read").await.unwrap();
    let result = terminal(&client, &fork.id).await;
    assert!(
        tool_result(&result, "read", Completed)
            .0
            .contains("private")
    );
    service.close().await.unwrap();
}

#[tokio::test]
async fn investigate_reuses_session_only_reader_without_opening_workspace_scope() {
    let profile = directory();
    let workspace = directory();
    let name = "notes.txt";
    fs::write(workspace.path().join(name), "on disk").unwrap();
    let provider = FakeProvider::new(vec![
        response(vec![
            edit("create", SESSION, name, "new", "", "session note"),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            read("private-read", SESSION, name),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            read("disk-read", Some("workspace"), name),
            ProviderEvent::Done,
        ]),
    ]);
    let (service, client) = file_service(profile.path(), provider.clone(), false).await;
    let c = client
        .create_with_settings(
            "fake",
            workspace.path().to_str().unwrap(),
            SessionSettings::default(),
        )
        .await
        .unwrap();
    assert_eq!(c.metadata.ask_tools, None);
    client.submit(&c.id, "Write a session file").await.unwrap();
    let before = terminal(&client, &c.id).await;
    let route = format!("/v1/conversations/{}/investigate", c.id);
    let question = || {
        client.call(
            "POST",
            &route,
            Some(json!({"quote":"note", "query":"what is in it?"})),
        )
    };
    assert_eq!(
        question().await.unwrap(),
        json!({"answer":"Completed answer"})
    );
    assert_eq!(question().await, Err(Error::Api(502)));
    assert_eq!(client.get(&c.id).await.unwrap(), before);
    service.close().await.unwrap();
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 5);
    let tool = requests[2]
        .tools
        .iter()
        .find(|t| t.name == "read_file")
        .unwrap();
    assert!(tool.parameters["properties"].get("scope").is_none());
    assert!(requests[3].messages.iter().any(|m| matches!(m, ContextMessage::Tool { call_id, text, .. } if call_id == "private-read" && text.contains("session note"))));
}

#[tokio::test]
async fn session_text_edits_are_exact_and_do_not_cross_workspace_scope() {
    let profile = directory();
    let workspace = directory();
    let name = "files/édition.ts";
    let provider = FakeProvider::new(vec![
        response(vec![
            edit("create", SESSION, name, "new", "", "session"),
            edit("local", None, name, "new", "", "disk"),
            edit("partial", SESSION, name, "", "session", "changed"),
            read("check", SESSION, name),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider, true).await;
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    client.submit(&c.id, "edit").await.unwrap();
    let approval = until_api(&client, &c.id, |s| s.approval.is_some())
        .await
        .approval
        .unwrap();
    assert_eq!(approval.call.name, "edit_file");
    client
        .call(
            "POST",
            &format!("/v1/conversations/{}/approvals", c.id),
            Some(json!({
                "operationID":approval.operation_id, "approvalID":approval.id,
                "approved":true, "remember":true
            })),
        )
        .await
        .unwrap();
    // The remaining edits should proceed without another prompt.
    let snapshot = terminal(&client, &c.id).await;
    let route = format!("/v1/conversations/{}/workspace", c.id);
    let next = directory();
    let switched = client
        .call("PUT", &route, Some(json!({"workspace": next.path()})))
        .await
        .unwrap();
    assert!(
        switched["metadata"]["askTools"]
            .as_array()
            .unwrap()
            .contains(&json!("edit_file"))
    );
    assert_eq!(switched["metadata"]["rememberedGrants"], json!([]));
    assert!(
        tool_result(&snapshot, "check", ToolOutcome::Completed)
            .0
            .contains("changed")
    );
    assert_eq!(
        std::fs::read_to_string(workspace.path().join(name)).unwrap(),
        "disk"
    );
    assert_eq!(
        std::fs::read_to_string(profile.path().join("sessions").join(c.id).join(name)).unwrap(),
        "changed"
    );
    service.close().await.unwrap();
}

#[tokio::test]
async fn api_create_stream_reconnect_and_durable_continuation() {
    let root = directory();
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
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    assert_eq!(
        client.health().await.unwrap(),
        json!({"version":1,"toolsEnabled":false})
    );
    let c = client
        .create_with_settings(
            "fake",
            root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    let op = client.submit(&c.id, "Hi").await.unwrap();
    let saved = terminal(&client, &c.id).await;
    assert_eq!(saved.operation.as_ref().unwrap().id, op);
    assert_eq!(saved.messages.last().unwrap().text(), "Completed answer");
    let mut reconnect = client.events(&c.id, CancellationToken::new());
    assert_eq!(
        snapshot(reconnect.next().await.unwrap().unwrap()).unwrap(),
        saved
    );
    drop(reconnect);
    let list = client.list().await.unwrap();
    assert_eq!(list[0]["id"], c.id);
    assert!(list[0].get("messages").is_none());
    assert!(service.address.ip().is_loopback());
    service.close().await.unwrap();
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
    assert_eq!(client.get(&c.id).await.unwrap(), saved);
    assert_eq!(p.count(), 1);
    client.submit(&c.id, "Continue explicitly").await.unwrap();
    assert_eq!(terminal(&client, &c.id).await.messages.len(), 4);
    assert_eq!(p.count(), 2);
    let disk: Value = serde_json::from_slice(
        &fs::read(
            root.path()
                .join("conversations")
                .join(format!("{}.json", c.id)),
        )
        .unwrap(),
    )
    .unwrap();
    assert_eq!(disk["operation"]["state"], "completed");
    service.close().await.unwrap();
}
#[tokio::test]
async fn same_conversation_exclusion_cross_conversation_concurrency_explicit_cancel() {
    let entered = CancellationToken::new();
    let ready = entered.clone();
    let p = FakeProvider::new(vec![
        script(move |r| {
            Box::pin(
                async_stream::try_stream! {yield ProviderEvent::Text("partial".into());ready.cancel();r.cancel.cancelled().await;Err(Error::Cancelled)?;},
            )
        }),
        answer(),
    ]);
    let f = setup(p.clone(), vec![]).await;
    let a = f
        .client
        .create_with_settings(
            "other/fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    let b = f
        .client
        .create_with_settings(
            "other/fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    let op = f.client.submit(&a.id, "hold").await.unwrap();
    entered.cancelled().await;
    assert_eq!(
        // This fake provider has externally managed credentials. Unrelated running
        // work no longer masks that validation error with a global busy rejection.
        f.client.disconnect("deepseek").await.unwrap_err(),
        Error::Api(400)
    );
    assert_eq!(
        f.client
            .update_settings(&a.id, SessionSettings::default())
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    assert_eq!(
        f.client.submit(&a.id, "duplicate").await.unwrap_err(),
        Error::Api(409)
    );
    assert_eq!(
        f.client.cancel(&a.id, &new_id()).await.unwrap_err(),
        Error::Api(409)
    );
    f.client.submit(&b.id, "independent").await.unwrap();
    assert_eq!(
        terminal(&f.client, &b.id).await.operation.unwrap().state,
        OperationState::Completed
    );
    let mut observer = f.client.events(&a.id, CancellationToken::new());
    observer.next().await.unwrap().unwrap();
    drop(observer);
    assert_eq!(
        f.client.get(&a.id).await.unwrap().operation.unwrap().state,
        OperationState::Running
    );
    assert_eq!(
        f.client.steer(&a.id, &new_id(), "stale").await.unwrap_err(),
        Error::Api(409)
    );
    let steered = f.client.steer(&a.id, &op, "new direction").await.unwrap();
    assert_eq!(steered["operationID"], op);
    assert_eq!(f.client.get(&a.id).await.unwrap().pending_input.len(), 1);
    f.client.cancel(&a.id, &op).await.unwrap();
    let interrupted = terminal(&f.client, &a.id).await;
    assert_eq!(
        interrupted.operation.unwrap().state,
        OperationState::Interrupted
    );
    assert_eq!(interrupted.messages.last().unwrap().text(), "partial");
    assert_eq!(p.count(), 2);
    f.service.close().await.unwrap();
}
async fn approval_case(approved: bool) {
    let executed = Arc::new(AtomicUsize::new(0));
    let counter = executed.clone();
    let f = setup(
        FakeProvider::new(vec![
            response(vec![call("call-1"), ProviderEvent::Done]),
            answer(),
        ]),
        vec![tool(Some("Exact test effect"), move |_| {
            counter.fetch_add(1, Ordering::SeqCst);
            async { Ok("done".into()) }
        })],
    )
    .await;
    let c = f
        .client
        .create_with_settings(
            "fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    f.client.submit(&c.id, "Act").await.unwrap();
    let pending = until_api(&f.client, &c.id, |s| s.approval.is_some()).await;
    let a = pending.approval.unwrap();
    assert_eq!(executed.load(Ordering::SeqCst), 0);
    assert_eq!(a.description, "Exact test effect");
    assert_eq!(
        f.client.get(&c.id).await.unwrap().operation.unwrap().state,
        OperationState::AwaitingApproval
    );
    let mut reconnect = f.client.events(&c.id, CancellationToken::new());
    let initial = snapshot(reconnect.next().await.unwrap().unwrap()).unwrap();
    drop(reconnect);
    assert_eq!(initial.approval.unwrap().id, a.id);
    assert!(initial.active_tool_call_id.is_none());
    for (action, body) in [
        (
            "cancel",
            json!({"operationID":a.operation_id,"unexpected":true}),
        ),
        (
            "approvals",
            json!({"operationID":a.operation_id,"approvalID":a.id,"approved":true,"unexpected":true}),
        ),
        (
            "approvals",
            json!({"operationID":a.operation_id,"approvalID":a.id,"approved":true,"remember":"true"}),
        ),
    ] {
        assert_eq!(
            f.client
                .call(
                    "POST",
                    &format!("/v1/conversations/{}/{action}", c.id),
                    Some(body)
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    assert_eq!(
        f.client.get(&c.id).await.unwrap().approval.unwrap().id,
        a.id
    );
    assert_eq!(
        f.client
            .approve(&c.id, &new_id(), &a.id, true)
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    assert_eq!(
        f.client
            .approve(&c.id, &a.operation_id, &new_id(), true)
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    f.client
        .approve(&c.id, &a.operation_id, &a.id, approved)
        .await
        .unwrap();
    assert_eq!(
        f.client
            .approve(&c.id, &a.operation_id, &a.id, true)
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    let final_state = terminal(&f.client, &c.id).await;
    assert!(final_state.messages.iter().any(|m|matches!(m,Message::Tool{outcome,..} if *outcome==if approved{ToolOutcome::Completed}else{ToolOutcome::Denied})));
    assert_eq!(executed.load(Ordering::SeqCst), usize::from(approved));
    f.service.close().await.unwrap();
}
#[tokio::test]
async fn api_approval_exact_single_use_executes() {
    approval_case(true).await;
}
#[tokio::test]
async fn api_approval_exact_single_use_denies() {
    approval_case(false).await;
}
#[tokio::test]
async fn shutdown_persists_pending_approval_without_execution_or_restart() {
    let root = directory();
    let p = FakeProvider::new(vec![response(vec![
        ProviderEvent::ToolCall(ToolCall {
            id: "write".into(),
            name: "edit_file".into(),
            arguments: json!({"path":"must-not-exist.txt","old_text":"","new_text":"test"})
                .as_object()
                .unwrap()
                .clone(),
        }),
        ProviderEvent::Done,
    ])]);
    let service = start_persistent_service(
        root.path(),
        p.clone(),
        true,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create_with_settings(
            "fake",
            root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    client.submit(&c.id, "Write").await.unwrap();
    until_api(&client, &c.id, |s| s.approval.is_some()).await;
    service.close().await.unwrap();
    let service = start_persistent_service(
        root.path(),
        p.clone(),
        true,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let restored = client.get(&c.id).await.unwrap();
    assert_eq!(
        restored.operation.unwrap().state,
        OperationState::Interrupted
    );
    assert!(restored.approval.is_none());
    assert_eq!(p.count(), 1);
    assert!(!root.path().join("must-not-exist.txt").exists());
    service.close().await.unwrap();
}
#[tokio::test]
async fn http_validation_rejects_malformed_unknown_browser_origin_without_inference() {
    let p = FakeProvider::new(vec![]);
    let f = setup(p.clone(), vec![]).await;
    let root = f.root.path().to_str().unwrap();
    assert_eq!(
        f.client.create("fake", "relative").await.unwrap_err(),
        Error::Api(400)
    );
    assert_eq!(
        f.client
            .call(
                "POST",
                "/v1/conversations",
                Some(json!({"model":"fake","workspace":root,"apiKey":"never-read"}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    assert_eq!(f.client.get("bad/id").await.unwrap_err(), Error::Api(400));
    assert_eq!(f.client.get(&new_id()).await.unwrap_err(), Error::Api(404));
    assert_eq!(
        f.client
            .call("POST", "/v1/conversations", Some(json!({"model":"fake"})))
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    let c = f.client.create("fake", root).await.unwrap();
    assert_eq!(
        f.client.submit(&c.id, " ").await.unwrap_err(),
        Error::Api(400)
    );
    assert_eq!(
        f.client
            .call(
                "POST",
                &format!("/v1/conversations/{}/approvals", c.id),
                Some(json!({"operationID":new_id(),"approvalID":new_id(),"approved":"true"}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    let raw = reqwest::Client::builder()
        .no_proxy()
        .default_headers({
            let mut headers = reqwest::header::HeaderMap::new();
            headers.insert(
                "authorization",
                format!("Bearer {}", support::API_TOKEN).parse().unwrap(),
            );
            headers
        })
        .build()
        .unwrap();
    assert_eq!(
        raw.get(format!(
            "http://127.0.0.1:{}/v1/health",
            f.service.address.port()
        ))
        .header("Origin", "https://example.com")
        .send()
        .await
        .unwrap()
        .status(),
        403
    );
    assert_eq!(
        raw.post(format!(
            "http://127.0.0.1:{}/v1/conversations",
            f.service.address.port()
        ))
        .header("Content-Type", "application/json")
        .body("{malformed")
        .send()
        .await
        .unwrap()
        .status(),
        400
    );
    assert_eq!(
        raw.post(format!(
            "http://127.0.0.1:{}/v1/conversations",
            f.service.address.port()
        ))
        .body("{}")
        .send()
        .await
        .unwrap()
        .status(),
        415
    );
    assert_eq!(p.count(), 0);
    f.service.close().await.unwrap();
}
#[tokio::test]
async fn private_profile_refuses_insecure_permissions_and_http_refuses_port_conflicts() {
    let root = directory();
    let insecure = root.path().join("public");
    fs::create_dir(&insecure).unwrap();
    fs::set_permissions(&insecure, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(private_directory(&insecure).await.is_err());
    let link = root.path().join("link");
    symlink(&insecure, &link).unwrap();
    assert!(private_directory(&link).await.is_err());
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let manager = Arc::new(AgentManager::default());
    assert!(
        start_service(ServiceOptions {
            access: support::http_access(),
            manager: manager.clone(),
            provider: FakeProvider::new(vec![]),
            tools: vec![],
            address: listener.local_addr().unwrap(),
        })
        .await
        .is_err()
    );
    manager.close().await.unwrap();
}
#[tokio::test]
async fn http_defaults_to_loopback_supports_explicit_network_binding_and_releases_port() {
    assert_eq!(DEFAULT_ADDRESS, "127.0.0.1:8765");
    for address in ["127.0.0.1:0", "[::1]:0", "0.0.0.0:0"] {
        let service = start_service(ServiceOptions {
            access: support::http_access(),
            manager: Arc::new(AgentManager::default()),
            provider: FakeProvider::new(vec![]),
            tools: vec![],
            address: address.parse().unwrap(),
        })
        .await
        .unwrap();
        let address = service.address;
        assert_eq!(
            AgentClient::new(address).unwrap().health().await.unwrap()["version"],
            1
        );
        service.close().await.unwrap();
        let listener = tokio::net::TcpListener::bind(address).await.unwrap();
        assert_eq!(listener.local_addr().unwrap(), address);
    }
}
#[tokio::test]
async fn http_auth_guards_every_route_and_native_capability_is_separate() {
    let f = setup(FakeProvider::new(vec![]), vec![]).await;
    let raw = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap();
    let base = format!("http://{}", f.service.address);
    for (method, path) in [
        ("GET", "/v1/health"),
        ("GET", "/v1/providers"),
        ("GET", "/v1/conversations"),
        ("POST", "/v1/conversations"),
        (
            "GET",
            "/v1/conversations/11111111-1111-4111-8111-111111111111/events",
        ),
        ("POST", "/v1/native/events"),
        ("DELETE", "/v1/providers/deepseek"),
    ] {
        for token in [None, Some("bad"), Some(support::NATIVE_TOKEN)] {
            let mut request = raw.request(
                method.parse::<reqwest::Method>().unwrap(),
                format!("{base}{path}"),
            );
            if let Some(token) = token {
                request = request.bearer_auth(token);
            }
            let response = request.body("{not-json").send().await.unwrap();
            assert_eq!(response.status(), 401);
            assert_eq!(response.headers()["www-authenticate"], "Bearer");
        }
    }
    for path in [
        "/v1/native/events",
        "/v1/native/permission",
        "/v1/native/results",
    ] {
        assert_eq!(
            raw.post(format!("{base}{path}"))
                .bearer_auth(support::API_TOKEN)
                .json(&json!({}))
                .send()
                .await
                .unwrap()
                .status(),
            403
        );
    }
    assert_eq!(
        raw.put(format!("{base}/v1/conversations/{}/desktop", new_id()))
            .bearer_auth(support::API_TOKEN)
            .json(&json!({"enabled":true,"frontendID":new_id()}))
            .send()
            .await
            .unwrap()
            .status(),
        403
    );
    assert!(
        f.client
            .list()
            .await
            .unwrap()
            .as_array()
            .unwrap()
            .is_empty()
    );
    // Multiple credentials are ambiguous, even when one is valid.
    assert_eq!(
        raw.get(format!("{base}/v1/health"))
            .header("Authorization", format!("Bearer {}", support::API_TOKEN))
            .header("Authorization", format!("Bearer {}", support::NATIVE_TOKEN))
            .send()
            .await
            .unwrap()
            .status(),
        401
    );
    assert_eq!(f.client.health().await.unwrap()["version"], 1);
    f.service.close().await.unwrap();
    assert!(HttpAccess::bearer("weak", None).is_err());
    assert!(HttpAccess::bearer(support::API_TOKEN, Some(support::API_TOKEN)).is_err());
    let service = start_service(ServiceOptions {
        access: HttpAccess::externally_secured(None).unwrap(),
        manager: Arc::new(AgentManager::default()),
        provider: FakeProvider::new(vec![]),
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let base = format!("http://{}", service.address);
    assert_eq!(
        raw.get(format!("{base}/v1/health"))
            .send()
            .await
            .unwrap()
            .status(),
        200
    );
    assert_eq!(
        raw.post(format!("{base}/v1/native/events"))
            .json(&json!({"osScreenPermission":true}))
            .send()
            .await
            .unwrap()
            .status(),
        403
    );
    service.close().await.unwrap();
}
struct Failing;
#[async_trait::async_trait]
impl ChatProvider for Failing {
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, exec_agent::Result<ProviderEvent>> {
        Box::pin(futures_util::stream::once(async {
            Err(Error::Tool("synthetic-private-error".into()))
        }))
    }
    async fn models(&self, _: CancellationToken) -> exec_agent::Result<Vec<ChatModel>> {
        Err(Error::Tool("synthetic-private-error".into()))
    }
}
#[tokio::test]
async fn discovery_and_provider_failures_do_not_leak_internal_credentials() {
    let f = setup(Arc::new(Failing), vec![]).await;
    assert_eq!(f.client.models().await.unwrap_err(), Error::Api(500));
    let c = f
        .client
        .create_with_settings(
            "fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    f.client.submit(&c.id, "Fail once").await.unwrap();
    let failed = terminal(&f.client, &c.id).await;
    assert_eq!(
        failed.operation.as_ref().unwrap().state,
        OperationState::Failed
    );
    assert!(
        !serde_json::to_string(&failed)
            .unwrap()
            .contains("synthetic-private-error")
    );
    f.service.close().await.unwrap();
}
#[tokio::test]
async fn service_shutdown_aborts_inference_disconnects_observers_without_retries() {
    let entered = CancellationToken::new();
    let p = FakeProvider::new(vec![waiting(entered.clone())]);
    let f = setup(p.clone(), vec![]).await;
    let c = f
        .client
        .create_with_settings(
            "fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    f.client.submit(&c.id, "Wait").await.unwrap();
    entered.cancelled().await;
    let mut events = f.client.events(&c.id, CancellationToken::new());
    events.next().await.unwrap().unwrap();
    tokio::time::timeout(Duration::from_secs(5), f.service.close())
        .await
        .unwrap()
        .unwrap();
    assert!(events.next().await.unwrap().is_err());
    assert!(p.requests.lock().unwrap()[0].cancel.is_cancelled());
    assert_eq!(p.count(), 1);
}
#[tokio::test]
async fn lost_mutation_responses_never_replayed_and_client_errors_hide_raw_bodies() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let attempts = Arc::new(AtomicUsize::new(0));
    let count = attempts.clone();
    let server = tokio::spawn(async move {
        for index in 0..2 {
            let (mut socket, _) = listener.accept().await.unwrap();
            count.fetch_add(1, Ordering::SeqCst);
            let mut request = vec![];
            loop {
                let mut chunk = [0; 4096];
                let size = socket.read(&mut chunk).await.unwrap();
                if size == 0 {
                    break;
                }
                request.extend_from_slice(&chunk[..size]);
                if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&request[..end]).to_lowercase();
                    let length = headers
                        .lines()
                        .find_map(|l| {
                            l.strip_prefix("content-length:")
                                .map(|s| s.trim().parse::<usize>().unwrap())
                        })
                        .unwrap_or(0);
                    if request.len() >= end + 4 + length {
                        break;
                    }
                }
            }
            if index == 1 {
                let body = "{\"error\":\"synthetic-secret\"}";
                socket.write_all(format!("HTTP/1.1 500 Internal Server Error\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).as_bytes()).await.unwrap();
            }
        }
    });
    let client = AgentClient::new(address).unwrap();
    assert!(
        client
            .submit(&new_id(), "Once only")
            .await
            .unwrap_err()
            .to_string()
            .contains("may have taken effect")
    );
    assert_eq!(attempts.load(Ordering::SeqCst), 1);
    assert_eq!(client.health().await.unwrap_err(), Error::Api(500));
    assert_eq!(attempts.load(Ordering::SeqCst), 2);
    server.await.unwrap();
}
#[tokio::test]
async fn attached_client_receives_live_deltas_before_terminal_completion() {
    let finish = CancellationToken::new();
    let held = finish.clone();
    let p = FakeProvider::new(vec![script(move |r| {
        Box::pin(
            async_stream::try_stream! {yield ProviderEvent::Text("Live 🌍".into());tokio::select!{_=held.cancelled()=>{},_=r.cancel.cancelled()=>{}}yield ProviderEvent::Done;},
        )
    })]);
    let f = setup(p, vec![]).await;
    let c = f
        .client
        .create_with_settings(
            "fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    let mut events = f.client.events(&c.id, CancellationToken::new());
    assert!(matches!(
        events.next().await.unwrap().unwrap(),
        ServiceEvent::Snapshot { .. }
    ));
    f.client.submit(&c.id, "Stream now").await.unwrap();
    let delta = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if let ServiceEvent::Runtime {
                event:
                    RuntimeEvent {
                        kind: EventKind::Text { delta, .. },
                        ..
                    },
                ..
            } = events.next().await.unwrap().unwrap()
            {
                break delta;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(delta, "Live 🌍");
    assert_eq!(
        f.client.get(&c.id).await.unwrap().operation.unwrap().state,
        OperationState::Running
    );
    finish.cancel();
    let final_state = terminal(&f.client, &c.id).await;
    assert_eq!(final_state.messages.last().unwrap().text(), delta);
    drop(events);
    f.service.close().await.unwrap();
}
#[tokio::test]
async fn api_tool_entry_reconnect_cancel_acceptance_and_settled_results() {
    let cleanup = CancellationToken::new();
    let held = cleanup.clone();
    let p = FakeProvider::new(vec![response(vec![call("effect-1"), ProviderEvent::Done])]);
    let f = setup(
        p.clone(),
        vec![tool(Some("Exact action"), move |_| {
            let held = held.clone();
            async move {
                held.cancelled().await;
                Ok("settled".into())
            }
        })],
    )
    .await;
    let c = f
        .client
        .create_with_settings(
            "fake",
            f.root.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    let op = f.client.submit(&c.id, "Act").await.unwrap();
    let pending = until_api(&f.client, &c.id, |s| s.approval.is_some()).await;
    let mut observer = f.client.events(&c.id, CancellationToken::new());
    observer.next().await.unwrap().unwrap();
    f.client
        .approve(&c.id, &op, &pending.approval.unwrap().id, true)
        .await
        .unwrap();
    let current = until_api(&f.client, &c.id, |s| s.active_tool_call_id.is_some()).await;
    assert_eq!(current.active_tool_call_id.as_deref(), Some("effect-1"));
    assert!(current.approval.is_none());
    assert_eq!(
        f.client.cancel(&c.id, &op).await.unwrap(),
        json!({"accepted":true,"operationID":op})
    );
    let cancelling = f.client.get(&c.id).await.unwrap();
    assert_eq!(
        cancelling.operation.unwrap().state,
        OperationState::Cancelling
    );
    assert_eq!(cancelling.active_tool_call_id.as_deref(), Some("effect-1"));
    assert_eq!(
        f.client.submit(&c.id, "Too early").await.unwrap_err(),
        Error::Api(409)
    );
    cleanup.cancel();
    let mut starts = 0;
    let mut finishes = 0;
    let final_state = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let frame = observer.next().await.unwrap().unwrap();
            if let ServiceEvent::Runtime {
                event,
                snapshot: Some(snapshot),
            } = &frame
            {
                match &event.kind {
                    EventKind::ToolStarted { .. } => {
                        starts += 1;
                        assert_eq!(snapshot.active_tool_call_id.as_deref(), Some("effect-1"));
                    }
                    EventKind::ToolFinished {
                        call_id,
                        message_id,
                        outcome,
                    } => {
                        finishes += 1;
                        assert!(snapshot.active_tool_call_id.is_none());
                        assert_eq!(call_id, "effect-1");
                        assert_eq!(*outcome, ToolOutcome::Completed);
                        assert!(snapshot.messages.iter().any(|m| m.id() == message_id));
                        assert_eq!(event.operation_id, op);
                    }
                    _ => {}
                }
            }
            if let Some(s) = snapshot(frame)
                && s.operation
                    .as_ref()
                    .is_some_and(|o| o.state == OperationState::Interrupted)
            {
                break s;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(starts, 1);
    assert_eq!(finishes, 1);
    assert!(final_state.active_tool_call_id.is_none());
    assert_eq!(final_state.messages.last().unwrap().text(), "settled");
    assert_eq!(p.count(), 1);
    assert_eq!(
        f.client.cancel(&c.id, &op).await.unwrap_err(),
        Error::Api(409)
    );
    drop(observer);
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn session_tool_selection_create_patch_metadata_and_validation() {
    let entered = CancellationToken::new();
    let f = setup(
        FakeProvider::new(vec![waiting(entered.clone())]),
        vec![exec_agent::tools::create_show_file_tool(true)],
    )
    .await;
    let default = f
        .client
        .create("fake", f.root.path().to_str().unwrap())
        .await
        .unwrap();
    assert_eq!(default.metadata.disabled_tools, ["shell"]);
    assert_eq!(
        default.metadata.ask_tools,
        LibraryConfiguration::default().default_ask_tools
    );
    let created = f
        .client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({
                "model":"fake", "workspace":f.root.path(), "disabledTools":["delegate"],
                "settings":SessionSettings::default(), "askTools":["inspect_file", "show_file"]
            })),
        )
        .await
        .unwrap();
    assert_eq!(created["metadata"]["disabledTools"], json!(["delegate"]));
    assert_eq!(created["metadata"]["askTools"], json!(["show_file"]));
    let id = created["id"].as_str().unwrap();
    let path = format!("/v1/conversations/{id}");
    for invalid in [
        json!(["unknown"]),
        json!(["delegate", "delegate"]),
        json!([""]),
        json!(null),
        json!("delegate"),
        json!([1]),
    ] {
        assert_eq!(
            f.client
                .call(
                    "PATCH",
                    &path,
                    Some(json!({"disabledTools":[], "askTools":invalid}))
                )
                .await,
            Err(Error::Api(400))
        );
        assert_eq!(
            f.client
                .call("PATCH", &path, Some(json!({"disabledTools":invalid})))
                .await
                .unwrap_err(),
            Error::Api(400)
        );
        assert_eq!(
            f.client
                .call(
                    "POST",
                    "/v1/conversations",
                    Some(json!({
                        "model":"fake", "workspace":f.root.path(), "disabledTools":invalid
                    })),
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    for invalid in [json!({}), json!({"disabledTools":[], "unexpected":true})] {
        assert_eq!(
            f.client
                .call("PATCH", &path, Some(invalid))
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    assert_eq!(
        f.client.call("GET", &path, None).await.unwrap()["metadata"]["disabledTools"],
        json!(["delegate"])
    );
    let updated = f
        .client
        .call("PATCH", &path, Some(json!({"disabledTools":[]})))
        .await
        .unwrap();
    assert_eq!(updated["metadata"]["disabledTools"], json!([]));
    assert_eq!(updated["metadata"]["askTools"], json!(["show_file"]));
    let updated = f
        .client
        .call(
            "PATCH",
            &path,
            Some(json!({"disabledTools":["delegate"], "askTools":[]})),
        )
        .await
        .unwrap();
    assert_eq!(updated["metadata"]["disabledTools"], json!(["delegate"]));
    assert_eq!(updated["metadata"]["askTools"], json!([]));
    f.client
        .call("PATCH", &path, Some(json!({"askTools":["inspect_file"]})))
        .await
        .unwrap();
    let listed = f
        .client
        .call("GET", "/v1/conversations", None)
        .await
        .unwrap();
    let summary = listed
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["id"] == id)
        .unwrap();
    assert_eq!(summary["metadata"]["disabledTools"], json!(["delegate"]));
    assert_eq!(summary["metadata"]["askTools"], json!(["show_file"]));
    assert_eq!(
        f.client.fork(id).await.unwrap().metadata.ask_tools,
        Some(vec!["show_file".into()])
    );
    f.client.submit(id, "hold").await.unwrap();
    entered.cancelled().await;
    let live = f
        .client
        .call(
            "PATCH",
            &path,
            Some(json!({"disabledTools":[], "askTools":[]})),
        )
        .await
        .unwrap();
    assert_eq!(live["metadata"]["disabledTools"], json!([]));
    assert_eq!(live["metadata"]["askTools"], json!([]));
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn live_ask_changes_apply_to_later_calls_without_answering_a_prompt() {
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let (ready, proceed) = (entered.clone(), release.clone());
    let provider = FakeProvider::new(vec![
        script(move |_| {
            Box::pin(async_stream::try_stream! {
                ready.cancel();
                proceed.cancelled().await;
                yield call("pending");
                yield call("later");
                yield ProviderEvent::Done;
            })
        }),
        answer(),
    ]);
    let f = setup(
        provider,
        vec![tool(None, |ctx| async move { Ok(ctx.call_id) })],
    )
    .await;
    let c = f
        .client
        .create("fake", f.root.path().to_str().unwrap())
        .await
        .unwrap();
    let path = format!("/v1/conversations/{}", c.id);
    f.client.submit(&c.id, "act").await.unwrap();
    entered.cancelled().await;
    f.client
        .call("PATCH", &path, Some(json!({"askTools":["change"]})))
        .await
        .unwrap();
    release.cancel();
    let pending = until_api(&f.client, &c.id, |s| s.approval.is_some())
        .await
        .approval
        .unwrap();
    assert_eq!(pending.call.id, "pending");
    f.client
        .call("PATCH", &path, Some(json!({"askTools":[]})))
        .await
        .unwrap();
    assert_eq!(
        f.client.get(&c.id).await.unwrap().approval.as_ref(),
        Some(&pending)
    );
    f.client
        .approve(&c.id, &pending.operation_id, &pending.id, false)
        .await
        .unwrap();
    let done = terminal(&f.client, &c.id).await;
    assert_eq!(done.metadata.ask_tools, Some(vec![]));
    tool_result(&done, "pending", ToolOutcome::Denied);
    assert_eq!(
        tool_result(&done, "later", ToolOutcome::Completed).0,
        "later"
    );
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn an_edit_approval_cannot_grant_newly_required_read_access() {
    let profile = directory();
    let provider = FakeProvider::new(vec![
        response(vec![
            edit("edit", SESSION, "note.txt", "new", "", "private"),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider, false).await;
    let created = client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({"model":"fake","workspace":null})),
        )
        .await
        .unwrap();
    let id = created["id"].as_str().unwrap();
    client.submit(id, "edit").await.unwrap();
    let pending = until_api(&client, id, |s| s.approval.is_some())
        .await
        .approval
        .unwrap();
    let path = format!("/v1/conversations/{id}");
    client
        .call("PATCH", &path, Some(json!({"askTools":["read_file"]})))
        .await
        .unwrap();
    client
        .approve(id, &pending.operation_id, &pending.id, true)
        .await
        .unwrap();
    let done = terminal(&client, id).await;
    tool_result(&done, "edit", ToolOutcome::NotExecuted);
    assert!(
        !profile
            .path()
            .join("sessions")
            .join(id)
            .join("note.txt")
            .exists()
    );
    service.close().await.unwrap();
}
