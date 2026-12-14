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
async fn workspace_updates_validate_paths_publish_snapshots_and_lock_after_acceptance() {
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
    terminal(&f.client, &c.id).await;
    assert_eq!(
        f.client.call("PUT", &path, Some(body)).await.unwrap_err(),
        Error::Api(409)
    );
    f.service.close().await.unwrap();
}

#[tokio::test]
async fn workspace_updates_reject_active_failed_and_interrupted_first_turns() {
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
        let body = json!({"workspace":f.root.path()});
        let operation = f.client.submit(&c.id, "first").await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
            .await
            .unwrap();
        let active = f
            .client
            .call("GET", &format!("/v1/conversations/{}", c.id), None)
            .await
            .unwrap();
        assert_eq!(active["canChangeWorkspace"], false);
        assert_eq!(
            f.client
                .call("PUT", &path, Some(body.clone()))
                .await
                .unwrap_err(),
            Error::Api(409)
        );
        if cancel {
            f.client.cancel(&c.id, &operation).await.unwrap();
        } else {
            release.cancel();
        }
        let finished = terminal(&f.client, &c.id).await;
        assert!(!finished.can_change_workspace);
        assert_eq!(
            finished.operation.unwrap().state,
            if cancel {
                OperationState::Interrupted
            } else {
                OperationState::Failed
            }
        );
        assert_eq!(
            f.client.call("PUT", &path, Some(body)).await.unwrap_err(),
            Error::Api(409)
        );
        assert_eq!(provider.count(), 1);
        f.service.close().await.unwrap();
    }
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

const HTML_NAME: &str = "sales.html";
const SESSION: Option<&str> = Some("session");
fn file_call(id: &str, name: &str, scope: Option<&str>, mut args: Value) -> ProviderEvent {
    if let Some(scope) = scope {
        args["scope"] = json!(scope);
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
    rev: &str,
    old: &str,
    new: &str,
) -> ProviderEvent {
    file_call(
        id,
        "edit_file",
        scope,
        json!({"path":path,"expected_revision":rev,"old_text":old,"new_text":new}),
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
fn show(id: &str, path: &str, revision: &str) -> ProviderEvent {
    file_call(
        id,
        "show_file",
        None,
        json!({"path":path,"revision":revision,"title":"Sales","summary":"Sales doubled."}),
    )
}
fn inspect(id: &str, path: &str, revision: &str, width: Option<u32>) -> ProviderEvent {
    file_call(
        id,
        "inspect_file",
        None,
        json!({"path":path,"revision":revision,"width":width}),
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
            assert_eq!(
                tools[name.as_str().unwrap()]["available"],
                available,
                "{name}"
            );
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
    use ToolOutcome::{Completed, Failed, NotExecuted};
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
    tool_result(&done, "list", NotExecuted);
    tool_result(&done, "implicit", Failed);
    tool_result(&done, "local", Failed);
    tool_result(&done, "private", Completed);
    tool_result(&done, "child", Completed);
    for request in provider.requests.lock().unwrap().iter() {
        assert!(request.instructions.contains("No workspace selected"));
        assert!(
            !request
                .tools
                .iter()
                .any(|d| matches!(d.name.as_str(), "list_files" | "shell" | "search_text"))
        );
        for name in ["read_file", "edit_file"] {
            let file = request.tools.iter().find(|d| d.name == name).unwrap();
            assert_eq!(
                file.parameters["properties"]["scope"]["enum"],
                json!(["session"])
            );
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
                "PUT",
                &format!("{path}/workspace"),
                Some(json!({"workspace":profile.path()}))
            )
            .await
            .unwrap_err(),
        Error::Api(409)
    );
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
async fn inherited_and_session_writer_opt_outs_filter_bundled_schemas_and_execution() {
    use ToolOutcome::{Completed, NotExecuted};
    let profile = directory();
    let workspace = directory();
    let calls = |phase: &str| {
        let draft =
            json!({"path":"sales.html", "expected_revision":"new", "html":"<p>Sales doubled.</p>"});
        response(vec![
            file_call("draft", "create_illustration", None, draft.clone()),
            // Renaming the specialized call must not make its whole-document
            // payload executable under an independently enabled edit_file.
            file_call("draft-as-edit", "edit_file", SESSION, draft),
            edit(
                "edit",
                Some("workspace"),
                &format!("{phase}.txt"),
                "new",
                "",
                "notes",
            ),
            ProviderEvent::Done,
        ])
    };
    let provider = FakeProvider::new(vec![calls("fork"), answer(), calls("parent"), answer()]);
    let (service, client) = file_service(profile.path(), provider.clone(), true).await;
    let defaults = client
        .call(
            "PATCH",
            "/v1/library",
            Some(json!({"defaultDisabledTools":["create_illustration"]})),
        )
        .await
        .unwrap();
    assert_eq!(
        defaults["defaultDisabledTools"],
        json!(["create_illustration"])
    );
    let parent = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let fork = client.fork(&parent.id).await.unwrap();
    assert_eq!(parent.metadata.disabled_tools, ["create_illustration"]);
    assert_eq!(fork.metadata.disabled_tools, parent.metadata.disabled_tools);
    // Change the parent after the fork: authoring is now allowed even though
    // neither general edits nor inspection/publication are authorized there.
    client
        .call(
            "PATCH",
            &format!("/v1/conversations/{}", parent.id),
            Some(json!({"disabledTools":["edit_file", "show_file"]})),
        )
        .await
        .unwrap();
    for (id, author) in [(&fork.id, false), (&parent.id, true)] {
        client
            .submit(id, "Draft a chart and edit the notes")
            .await
            .unwrap();
        let s = terminal(&client, id).await;
        let draft = tool_result(&s, "draft", if author { Completed } else { NotExecuted });
        let edit = tool_result(&s, "edit", if author { NotExecuted } else { Completed });
        let (_, details) = tool_result(
            &s,
            "draft-as-edit",
            if author {
                NotExecuted
            } else {
                ToolOutcome::Failed
            },
        );
        assert!(details.is_null());
        if author {
            assert_eq!(
                draft.1["type"], "session_file",
                "authoring must not publish"
            );
            assert_eq!(s.resources.len(), 1);
            assert_eq!(s.resources[0].call_id, "draft");
            assert!(edit.0.contains("disabled for this session"));
        } else {
            assert!(draft.0.contains("disabled for this session"));
            assert!(
                s.resources.is_empty(),
                "a denied draft must not reserve a file"
            );
        }
    }
    assert_eq!(
        fs::read_to_string(workspace.path().join("fork.txt")).unwrap(),
        "notes"
    );
    assert!(!workspace.path().join("parent.txt").exists());
    assert!(!workspace.path().join("sales.html").exists());
    service.close().await.unwrap();
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 4);
    for (request, author) in requests.iter().zip([false, false, true, true]) {
        let offered = |name| request.tools.iter().any(|tool| tool.name == name);
        assert_eq!(offered("create_illustration"), author);
        for name in ["edit_file", "show_file", "inspect_file"] {
            assert_eq!(offered(name), !author, "{name}");
        }
    }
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
        response(vec![read("disk-read", None, name), ProviderEvent::Done]),
    ]);
    let (service, client) = file_service(profile.path(), provider.clone(), false).await;
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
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
    assert_eq!(
        tool.parameters["properties"]["scope"]["enum"],
        json!(["session"])
    );
    assert!(requests[3].messages.iter().any(|m| matches!(m, ContextMessage::Tool { call_id, text, .. } if call_id == "private-read" && text.contains("1: session note"))));
}

#[tokio::test]
async fn session_files_require_edit_approval_and_publish_without_workspace_tools() {
    use ToolOutcome::{Completed, Denied, Failed, NotExecuted};
    // Raw byte cap, not encoded JSON length. The read preview stays bounded even for a single long line.
    let source = format!("<p>{}</p>!", "é\"a".repeat((256 * 1024 - 8) / 4));
    assert_eq!(source.len(), 256 * 1024);
    let revision = exec_agent::tools::revision(source.as_bytes());
    let profile = directory();
    let workspace = directory();
    fs::write(workspace.path().join(HTML_NAME), "workspace only").unwrap();
    let provider = FakeProvider::new(vec![
        response(vec![
            edit("write", SESSION, HTML_NAME, "new", "", &source),
            edit("denied", SESSION, HTML_NAME, &revision, "!", "?"),
            read("read", SESSION, HTML_NAME),
            show("show", HTML_NAME, &revision),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            show("disabled", HTML_NAME, &revision),
            edit("large", SESSION, HTML_NAME, &revision, "!", "!!"),
            read("implicit-read", None, HTML_NAME),
            read("workspace-read", Some("workspace"), HTML_NAME),
            edit("implicit-edit", None, "one.txt", "new", "", "one"),
            edit(
                "workspace-edit",
                Some("workspace"),
                "two.txt",
                "new",
                "",
                "two",
            ),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider.clone(), false).await;
    let c = client
        .create_with_settings(
            "fake",
            workspace.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(client.health().await.unwrap()["toolsEnabled"], false);
    let availability = client
        .call(
            "POST",
            "/v1/tools/availability",
            Some(json!({"conversationID":c.id,"model":"fake","names":["create_illustration","edit_file","read_file","show_file","inspect_file","write_html","read_html","inspect_html","show_html","show_visual"]})),
        )
        .await
        .unwrap();
    // Even without the packaged WebKit helper, inspect_file handles managed images.
    for name in [
        "create_illustration",
        "edit_file",
        "read_file",
        "show_file",
        "inspect_file",
    ] {
        assert_eq!(availability[name]["available"], true, "{name}");
    }
    for legacy in [
        "write_html",
        "read_html",
        "inspect_html",
        "show_html",
        "show_visual",
    ] {
        assert_eq!(availability[legacy]["available"], false, "{legacy}");
    }
    client.submit(&c.id, "Create and show").await.unwrap();
    // This fixture streams multiple full-size snapshots, including escaped approval text.
    let timeout = Duration::from_secs(20);
    let finished =
        |s: &ConversationSnapshot| s.operation.as_ref().is_some_and(|o| !o.state.active());
    for (id, approve, owned_versions) in [("write", true, 0), ("denied", false, 1)] {
        let pending = until_api_for(&client, &c.id, timeout, |s| {
            s.approval.as_ref().is_some_and(|a| a.call.id == id)
        })
        .await;
        let a = pending.approval.unwrap();
        assert_eq!(a.call.name, "edit_file");
        assert_eq!(a.call.arguments["scope"], "session");
        assert!(matches!(a.details, Some(ToolDetails::Edit { .. })));
        if id == "write" {
            assert!(
                a.description
                    .ends_with(&serde_json::to_string(&source).unwrap())
            );
            assert!(matches!(
                a.details,
                Some(ToolDetails::Edit {
                    truncated: true,
                    ..
                })
            ));
        }
        assert_eq!(pending.resources.len(), owned_versions);
        client
            .approve(&c.id, &a.operation_id, &a.id, approve)
            .await
            .unwrap();
    }
    let s = until_api_for(&client, &c.id, timeout, finished).await;
    assert_eq!(s.resources.len(), 1);
    let file = &s.resources[0];
    assert_eq!(
        (file.kind, file.call_id.as_str()),
        (ResourceKind::File, "write")
    );
    let (text, details) = tool_result(&s, "write", Completed);
    assert!(text.contains(&revision) && !text.contains("<p>") && !text.contains(&file.id));
    assert_eq!(
        details,
        json!({"type":"session_file","name":HTML_NAME,"revision":revision,"fileId":file.id})
    );
    assert!(tool_result(&s, "denied", Denied).1.is_null());
    assert_eq!(
        tool_result(&s, "read", Completed),
        (
            format!("Revision: {revision}\n[Output truncated at 32 KiB.]").as_str(),
            Value::Null
        )
    );
    assert_eq!(
        tool_result(&s, "show", Completed),
        (
            "Sales doubled.",
            json!({"type":"html","version":1,"name":HTML_NAME,"revision":revision,"source":source})
        )
    );
    let attach = client
        .call(
            "POST",
            &format!("/v1/conversations/{}/turns", c.id),
            Some(json!({"text":"attach", "files":[file.id]})),
        )
        .await;
    assert!(attach.is_err(), "draft IDs are not user attachment IDs");
    client
        .call(
            "PATCH",
            &format!("/v1/conversations/{}", c.id),
            Some(json!({"disabledTools":["show_file"]})),
        )
        .await
        .unwrap();
    client.submit(&c.id, "Continue").await.unwrap();
    let s = until_api_for(&client, &c.id, timeout, finished).await;
    assert!(tool_result(&s, "disabled", NotExecuted).1.is_null());
    for id in [
        "large",
        "implicit-read",
        "workspace-read",
        "implicit-edit",
        "workspace-edit",
    ] {
        assert!(tool_result(&s, id, Failed).1.is_null());
    }
    assert_eq!(s.resources.len(), 1);
    assert_eq!(
        fs::read_to_string(workspace.path().join(HTML_NAME)).unwrap(),
        "workspace only"
    );
    assert_eq!(fs::read_dir(workspace.path()).unwrap().count(), 1);
    service.close().await.unwrap();
    let requests = provider.requests.lock().unwrap();
    for name in [
        "create_illustration",
        "edit_file",
        "read_file",
        "show_file",
        "inspect_file",
    ] {
        assert!(requests[0].tools.iter().any(|t| t.name == name), "{name}");
    }
    let show_schema = &requests[0]
        .tools
        .iter()
        .find(|t| t.name == "show_file")
        .unwrap()
        .parameters;
    assert_eq!(
        show_schema["properties"]["preferred_height"]["default"],
        320
    );
    for name in [
        "write_html",
        "read_html",
        "inspect_html",
        "show_html",
        "show_visual",
        "list_files",
        "search_text",
        "shell",
    ] {
        assert!(!requests[0].tools.iter().any(|t| t.name == name), "{name}");
    }
    for name in ["show_file", "inspect_file"] {
        assert!(!requests[2].tools.iter().any(|t| t.name == name), "{name}");
    }
}

#[tokio::test]
async fn session_text_edits_are_exact_and_do_not_cross_workspace_scope() {
    use ToolOutcome::{Completed, Failed};
    use exec_agent::tools::revision;
    let profile = directory();
    let workspace = directory();
    let name = "notes.v2-a_1.md";
    let disk = workspace.path().join(name);
    fs::write(&disk, "local").unwrap();
    let original = "aaa before\nsecond line";
    let rev = revision(original.as_bytes());
    let updated = revision("aaa café\nsecond line".as_bytes());
    let svg = r#"<svg xmlns="http://www.w3.org/2000/svg"><circle r="4"/></svg>"#;
    let svg_rev = revision(svg.as_bytes());
    let provider = FakeProvider::new(vec![
        response(vec![
            edit("create", SESSION, name, "new", "", original),
            edit("overlap", SESSION, name, &rev, "aa", "x"),
            edit("missing", SESSION, name, &rev, "Before", "x"),
            edit("partial", SESSION, name, &rev, "before", "café"),
            edit("local", None, name, &revision(b"local"), "local", "disk"),
            read("session", SESSION, name),
            read("default", None, name),
            read("workspace", Some("workspace"), name),
            read("alias", SESSION, "./notes.v2-a_1.md"),
            edit("nested", SESSION, "sub/draft.md", "new", "", "x"),
            edit("traversal", SESSION, "../draft.md", "new", "", "x"),
            edit("unicode", SESSION, "café.md", "new", "", "x"),
            edit("binary", SESSION, "notes.bin", "new", "", "a\0b"),
            show("show-text", name, &updated),
            inspect("inspect-text", name, &updated, None),
            edit("create-svg", SESSION, "shape.svg", "new", "", svg),
            show("show-svg", "shape.svg", &svg_rev),
            inspect("svg-without-helper", "shape.svg", &svg_rev, Some(480)),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider, true).await;
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    client.submit(&c.id, "Edit both files").await.unwrap();
    let s = terminal(&client, &c.id).await;
    for id in [
        "overlap",
        "missing",
        "alias",
        "nested",
        "traversal",
        "unicode",
        "binary",
        "show-text",
        "inspect-text",
    ] {
        assert!(tool_result(&s, id, Failed).1.is_null());
    }
    let (error, details) = tool_result(&s, "svg-without-helper", Failed);
    assert!(
        error.contains("unavailable") && details.is_null(),
        "{error}"
    );
    assert_eq!(tool_result(&s, "create", Completed).1["revision"], rev);
    assert_eq!(tool_result(&s, "partial", Completed).1["revision"], updated);
    assert_eq!(
        tool_result(&s, "create-svg", Completed).1["revision"],
        svg_rev
    );
    assert_eq!(
        tool_result(&s, "show-svg", Completed),
        (
            "Sales doubled.",
            json!({
                "type":"svg", "version":1, "name":"shape.svg", "revision":svg_rev, "source":svg
            })
        )
    );
    assert_eq!(s.resources.len(), 3);
    assert_eq!(
        tool_result(&s, "session", Completed).0,
        format!("Revision: {updated}\n1: aaa café\n")
    );
    for id in ["default", "workspace"] {
        assert_eq!(
            tool_result(&s, id, Completed).0,
            format!("Revision: {}\n1: disk\n", revision(b"disk"))
        );
    }
    assert_eq!(fs::read_to_string(disk).unwrap(), "disk");
    service.close().await.unwrap();
}

#[tokio::test]
async fn html_ownership_is_rebuilt_from_history_after_fork_clear_and_restart() {
    use ToolOutcome::{Completed, Failed};
    let profile = directory();
    let workspace = directory();
    let a = "<p>First</p>";
    let b = "<p>Replacement</p>";
    let rev = exec_agent::tools::revision(a.as_bytes());
    // The other conversation has both a same-name upload and a matching workspace
    // revision. Neither authorizes reading or publishing a session file.
    fs::write(workspace.path().join(HTML_NAME), a).unwrap();
    let provider = FakeProvider::new(vec![
        response(vec![
            edit("original", SESSION, HTML_NAME, "new", "", a),
            show("original-show", HTML_NAME, &rev),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            edit("update", SESSION, HTML_NAME, &rev, "First", "Replacement"),
            show("stale", HTML_NAME, &rev),
            edit(
                "stale-write",
                SESSION,
                HTML_NAME,
                &rev,
                "Replacement",
                "First",
            ),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            read("attachment", SESSION, HTML_NAME),
            show("foreign", HTML_NAME, &rev),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            read("cleared", SESSION, HTML_NAME),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            show("fork-show", HTML_NAME, &rev),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider.clone(), true).await;
    let folder = workspace.path().to_str().unwrap();
    let c = client.create("fake", folder).await.unwrap();
    client.submit(&c.id, "Draft").await.unwrap();
    let s = terminal(&client, &c.id).await;
    assert_eq!(tool_result(&s, "original", Completed).1["revision"], rev);
    let fork = client.fork(&c.id).await.unwrap();
    assert_eq!(fork.resources, s.resources);
    client.submit(&c.id, "Replace").await.unwrap();
    let s = terminal(&client, &c.id).await;
    assert_eq!(s.resources.len(), 2);
    assert_ne!(s.resources[0].id, s.resources[1].id);
    assert_eq!(tool_result(&s, "original-show", Completed).1["source"], a);
    assert_eq!(
        tool_result(&s, "update", Completed).1["revision"],
        exec_agent::tools::revision(b.as_bytes())
    );
    for id in ["stale", "stale-write"] {
        assert!(tool_result(&s, id, Failed).1.is_null());
    }
    let other = client.create("fake", folder).await.unwrap();
    let path = format!("/v1/conversations/{}", other.id);
    let attachment = client
        .call(
            "POST",
            &format!("{path}/files"),
            Some(json!({"name":HTML_NAME,"base64":"YWJj"})),
        )
        .await
        .unwrap();
    client
        .call(
            "POST",
            &format!("{path}/turns"),
            Some(json!({"text":"Read and show","files":[attachment["id"]]})),
        )
        .await
        .unwrap();
    let other = terminal(&client, &other.id).await;
    for id in ["attachment", "foreign"] {
        assert!(tool_result(&other, id, Failed).1.is_null());
    }
    client
        .call(
            "POST",
            &format!("/v1/conversations/{}/clear", c.id),
            Some(json!({})),
        )
        .await
        .unwrap();
    service.close().await.unwrap();

    let (service, client) = file_service(profile.path(), provider, true).await;
    client.submit(&c.id, "Read cleared draft").await.unwrap();
    assert!(
        tool_result(&terminal(&client, &c.id).await, "cleared", Failed)
            .1
            .is_null()
    );
    client.delete(&c.id).await.unwrap();
    client
        .submit(&fork.id, "Publish inherited draft")
        .await
        .unwrap();
    let shown = terminal(&client, &fork.id).await;
    assert_eq!(tool_result(&shown, "fork-show", Completed).1["source"], a);
    client.delete(&fork.id).await.unwrap();
    for version in s.resources {
        assert!(
            !profile
                .path()
                .join("session-files")
                .join(format!("{}.json", version.id))
                .exists()
        );
    }
    service.close().await.unwrap();
}

struct Vision(Arc<FakeProvider>);

#[async_trait::async_trait]
impl ChatProvider for Vision {
    async fn accepts_images(&self, _: &str, _: CancellationToken) -> exec_agent::Result<bool> {
        Ok(true)
    }

    fn stream(
        &self,
        request: ProviderRequest,
    ) -> BoxStream<'static, exec_agent::Result<ProviderEvent>> {
        self.0.stream(request)
    }
}

#[tokio::test]
async fn managed_files_reuse_fork_assets_and_only_authorized_inspections_send_pixels() {
    use ToolOutcome::{Completed, Failed, NotExecuted};
    use base64::{Engine, engine::general_purpose::STANDARD};
    use image::{DynamicImage, ImageFormat};
    use std::io::Cursor;

    let profile = directory();
    let workspace = directory();
    let folder = workspace.path().to_str().unwrap();
    let seed = Arc::new(Vision(FakeProvider::new(vec![answer()])));
    let (service, client) = file_service(profile.path(), seed, false).await;
    let owner = client.create("fake", folder).await.unwrap();
    let other = client.create("fake", folder).await.unwrap();
    let mut images = vec![];
    let mut originals = vec![];
    for (name, format) in [
        ("plot.png", ImageFormat::Png),
        ("photo.jpg", ImageFormat::Jpeg),
    ] {
        let mut bytes = Cursor::new(vec![]);
        DynamicImage::new_rgb8(2, 3)
            .write_to(&mut bytes, format)
            .unwrap();
        let bytes = bytes.into_inner();
        images.push(client.upload_image(&owner.id, name, &bytes).await.unwrap());
        originals.push(bytes);
    }
    fs::write(workspace.path().join("plot.png"), &originals[0]).unwrap();
    client
        .submit_images(&owner.id, "Remember these", &images)
        .await
        .unwrap();
    assert_eq!(
        terminal(&client, &owner.id).await.operation.unwrap().state,
        OperationState::Completed
    );
    let fork = client.fork(&owner.id).await.unwrap();
    service.close().await.unwrap();

    // Use real identifiers and exact digests even in the negative cases. A disk lookup
    // or basename fallback must not bypass the fork's consumed-history boundary.
    let asset = format!("asset:{}", images[0].id);
    let revision = &images[0].sha256;
    let attempt = |prefix: &str, path: &str, rev: &str| {
        [
            show(&format!("{prefix}-show"), path, rev),
            inspect(&format!("{prefix}-inspect"), path, rev, None),
        ]
    };
    let batch = |calls: Vec<ProviderEvent>| {
        response(calls.into_iter().chain([ProviderEvent::Done]).collect())
    };
    let mut allowed = vec![];
    for (image, width) in images.iter().zip([None, Some(480)]) {
        let path = format!("asset:{}", image.id);
        allowed.push(show(&format!("show-{}", image.name), &path, &image.sha256));
        allowed.push(inspect(
            &format!("inspect-{}", image.name),
            &path,
            &image.sha256,
            width,
        ));
    }
    allowed.extend(attempt("wrong-revision", &asset, &images[1].sha256));
    allowed.extend(attempt("workspace", "plot.png", revision));
    let model = FakeProvider::new(vec![
        batch(attempt("foreign", &asset, revision).into()),
        answer(),
        batch(attempt("disabled", &asset, revision).into()),
        answer(),
        batch(allowed),
        answer(),
        answer(), // revoke permission after valid inspections are already in history
    ]);
    let (service, client) =
        file_service(profile.path(), Arc::new(Vision(model.clone())), false).await;
    client.delete(&owner.id).await.unwrap();
    client
        .submit(&other.id, "Try an asset from another chat")
        .await
        .unwrap();
    let foreign = terminal(&client, &other.id).await;
    for id in ["foreign-show", "foreign-inspect"] {
        assert!(tool_result(&foreign, id, Failed).1.is_null());
    }

    let route = format!("/v1/conversations/{}", fork.id);
    client
        .call(
            "PATCH",
            &route,
            Some(json!({"disabledTools":["show_file"]})),
        )
        .await
        .unwrap();
    client
        .submit(&fork.id, "Try both tools while disabled")
        .await
        .unwrap();
    let denied = terminal(&client, &fork.id).await;
    for id in ["disabled-show", "disabled-inspect"] {
        assert!(tool_result(&denied, id, NotExecuted).1.is_null());
    }
    client
        .call("PATCH", &route, Some(json!({"disabledTools":[]})))
        .await
        .unwrap();
    client
        .submit(&fork.id, "Show and inspect the originals")
        .await
        .unwrap();
    let shown = terminal(&client, &fork.id).await;
    for id in [
        "wrong-revision-show",
        "wrong-revision-inspect",
        "workspace-show",
        "workspace-inspect",
    ] {
        assert!(tool_result(&shown, id, Failed).1.is_null());
    }
    assert_eq!(
        shown.resources, fork.resources,
        "show/inspect must not copy assets"
    );
    for image in &images {
        assert_eq!(
            tool_result(&shown, &format!("show-{}", image.name), Completed),
            (
                "Sales doubled.",
                json!({"type":"shown_image", "image":image})
            )
        );
        assert_eq!(
            tool_result(&shown, &format!("inspect-{}", image.name), Completed).1,
            json!({"type":"file_inspection", "image":image})
        );
    }
    client
        .call(
            "PATCH",
            &route,
            Some(json!({"disabledTools":["show_file"]})),
        )
        .await
        .unwrap();
    client
        .submit(&fork.id, "Continue without private previews")
        .await
        .unwrap();
    assert_eq!(
        terminal(&client, &fork.id).await.operation.unwrap().state,
        OperationState::Completed
    );
    // No orphaned preview blobs or workspace copies after the last owner goes away.
    client.delete(&fork.id).await.unwrap();
    assert_eq!(
        fs::read_dir(profile.path().join("images")).unwrap().count(),
        0
    );
    assert_eq!(fs::read_dir(workspace.path()).unwrap().count(), 1);
    assert_eq!(
        fs::read(workspace.path().join("plot.png")).unwrap(),
        originals[0]
    );
    service.close().await.unwrap();

    let requests = model.requests.lock().unwrap();
    assert_eq!(requests.len(), 7);
    let revoked = &requests[6];
    assert_eq!(revoked.images.len(), 1);
    assert!(
        revoked
            .images
            .keys()
            .all(|i| matches!(revoked.messages[*i], ContextMessage::User { .. }))
    );
    assert!(
        requests[1].images.is_empty(),
        "foreign calls supplied pixels"
    );
    // The disabled fork can still see the user's original attachments, but neither
    // spoofed tool call may supply new private input. Hiding schemas alone isn't enough.
    let denied = &requests[3];
    assert_eq!(denied.images.len(), 1);
    assert!(
        denied
            .images
            .keys()
            .all(|i| matches!(denied.messages[*i], ContextMessage::User { .. }))
    );
    let allowed = &requests[5];
    assert_eq!(allowed.images.len(), 1 + images.len());
    for (image, bytes) in images.iter().zip(&originals) {
        let id = format!("inspect-{}", image.name);
        let index = allowed
            .messages
            .iter()
            .position(|m| matches!(m, ContextMessage::Tool { call_id, .. } if call_id == &id))
            .unwrap();
        let inputs = &allowed.images[&index];
        assert_eq!(inputs.len(), 1);
        assert_eq!(inputs[0].media_type, image.media_type);
        assert_eq!(STANDARD.decode(&inputs[0].base64).unwrap(), *bytes);
    }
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
            "fake",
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
            "fake",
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
    let p=FakeProvider::new(vec![response(vec![ProviderEvent::ToolCall(ToolCall{id:"write".into(),name:"edit_file".into(),arguments:json!({"path":"must-not-exist.txt","expected_revision":"new","old_text":"","new_text":"test"}).as_object().unwrap().clone()}),ProviderEvent::Done])]);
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
    let f = setup(FakeProvider::new(vec![waiting(entered.clone())]), vec![]).await;
    let default = f
        .client
        .create("fake", f.root.path().to_str().unwrap())
        .await
        .unwrap();
    assert_eq!(default.metadata.disabled_tools, ["shell"]);
    let created = f
        .client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({
                "model":"fake", "workspace":f.root.path(), "disabledTools":["delegate"]
            })),
        )
        .await
        .unwrap();
    assert_eq!(created["metadata"]["disabledTools"], json!(["delegate"]));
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
    assert_eq!(summary["metadata"]["disabledTools"], json!([]));
    f.client.submit(id, "hold").await.unwrap();
    entered.cancelled().await;
    assert_eq!(
        f.client
            .call("PATCH", &path, Some(json!({"disabledTools":["delegate"]})))
            .await
            .unwrap_err(),
        Error::Api(409)
    );
    f.service.close().await.unwrap();
}
