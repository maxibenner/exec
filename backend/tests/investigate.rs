mod support;

use async_trait::async_trait;
use exec_agent::{Error, ProviderFailure, Result, core::*, manager::AgentManager, service::*};
use serde_json::{Value, json};
use std::{
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use support::*;
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Audit {
    writes: AtomicUsize,
    steered: CancellationToken,
}
#[async_trait]
impl Checkpoint for Audit {
    async fn save(&self, record: ConversationRecord) -> Result<()> {
        self.writes.fetch_add(1, Ordering::SeqCst);
        if !record.pending_input.is_empty() {
            self.steered.cancel();
        }
        Ok(())
    }
    async fn diagnostic(&self, _: SessionDiagnostic) -> Result<()> {
        self.writes.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

#[tokio::test]
async fn investigate_during_approval_cannot_run_parent_action_or_change_parent_or_queue() {
    let audit = Arc::new(Audit::default());
    let provider = FakeProvider::new(vec![
        response(vec![call("pending-call"), ProviderEvent::Done]),
        response(vec![
            ProviderEvent::Text("partial".into()),
            call("unexpected"),
            ProviderEvent::Done,
        ]),
        response(vec![
            ProviderEvent::Text("draft".into()),
            ProviderEvent::TextSnapshot("final".into()),
            ProviderEvent::Metadata {
                state: Some(json!({"private":"discard"})),
                usage: None,
            },
            ProviderEvent::Done,
        ]),
    ]);
    let executions = Arc::new(AtomicUsize::new(0));
    let count = executions.clone();
    let mut opts = options(
        provider.clone(),
        vec![tool(Some("confirm"), move |_| {
            count.fetch_add(1, Ordering::SeqCst);
            async { Ok("ran".into()) }
        })],
    );
    opts.checkpoint = Some(audit.clone());
    opts.settings.system_prompt = "custom style".into();
    opts.settings.effort = Some("high".into());
    let c = Conversation::new(opts, None).unwrap();
    let parent = c
        .submit_with_instructions("parent input".into(), Some("frozen project rules".into()))
        .unwrap();
    approval(&c).await;
    c.steer(&parent.operation_id, "queued secret".into())
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), audit.steered.cancelled())
        .await
        .unwrap();
    let before = c.record();
    let (snapshot, mut events) = c.subscribe();
    let writes = audit.writes.load(Ordering::SeqCst);
    assert!(matches!(
        c.investigate("passage", "why?", CancellationToken::new())
            .await,
        Err(Error::Provider(_))
    ));
    assert_eq!(
        c.investigate("passage", "why?", CancellationToken::new())
            .await
            .unwrap(),
        "final"
    );
    assert_eq!(executions.load(Ordering::SeqCst), 0);
    assert_eq!(audit.writes.load(Ordering::SeqCst), writes);
    assert_eq!(c.record(), before);
    assert_eq!(c.snapshot(), snapshot);
    assert!(events.try_recv().is_err());
    {
        let requests = provider.requests.lock().unwrap();
        assert_eq!(requests.len(), 3);
        for r in &requests[1..] {
            assert!(r.tools.is_empty());
            assert!(!r.instructions.contains("Exec-Result-Refs:"));
            assert_eq!(r.model, before.model);
            assert_eq!(r.effort.as_deref(), Some("high"));
            for expected in ["custom style", "frozen project rules", &before.workspace] {
                assert!(r.instructions.contains(expected));
            }
            // Exactly the parent request prefix (no orphan/unfinished call, no steering),
            // then the private question as user data.
            let end = r.messages.len() - 1;
            assert_eq!(r.messages[..end], requests[0].messages);
            assert_eq!(r.message_ids[..end], requests[0].message_ids);
            assert_eq!(r.message_ids.len(), r.messages.len());
            let ContextMessage::User { text } = &r.messages[end] else {
                panic!()
            };
            assert_eq!(
                serde_json::from_str::<Value>(text).unwrap(),
                json!({"quote":"passage", "query":"why?"})
            );
        }
        assert!(!requests[0].cancel.is_cancelled());
    }
    assert!(c.cancel(&parent.operation_id));
    assert_eq!(complete(parent).await.state, OperationState::Interrupted);
}

async fn serve(provider: Arc<FakeProvider>, access: HttpAccess) -> (Service, Arc<Conversation>) {
    let manager = Arc::new(AgentManager::default());
    let conversation = manager
        .create(options(provider.clone(), vec![]))
        .await
        .unwrap();
    let service = start_service(ServiceOptions {
        manager,
        provider,
        access,
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    (service, conversation)
}

#[tokio::test]
async fn investigate_http_requires_local_bearer_and_exact_bounded_contract() {
    let provider = FakeProvider::new(vec![answer()]);
    let (service, c) = serve(provider.clone(), http_access()).await;
    let url = format!(
        "http://{}/v1/conversations/{}/investigate",
        service.address, c.id
    );
    let client = reqwest::Client::builder().no_proxy().build().unwrap();
    let post = || client.post(&url).bearer_auth(API_TOKEN);
    let valid = json!({"quote":"\"line\"\n🌱", "query":"why?"});
    for (req, expected) in [
        (client.post(&url).json(&valid), 401),
        (
            post().header("Origin", "https://example.com").json(&valid),
            403,
        ),
        (client.get(&url).bearer_auth(API_TOKEN), 405),
        (
            client.post(format!("{url}/extra")).bearer_auth(API_TOKEN),
            404,
        ),
        (
            client.post(format!("{url}?q=a")).bearer_auth(API_TOKEN),
            404,
        ),
        (
            client
                .post(url.replace(&c.id, "invalid"))
                .bearer_auth(API_TOKEN),
            400,
        ),
        (
            client
                .post(url.replace(&c.id, &new_id()))
                .bearer_auth(API_TOKEN)
                .json(&valid),
            404,
        ),
        (post().body(valid.to_string()), 415),
        (post().json(&json!(["quote", "query"])), 400),
        (post().json(&json!({"quote":"only"})), 400),
        (
            post().json(&json!({"quote":"a","query":"b","extra":true})),
            400,
        ),
        (post().json(&json!({"quote":" \n", "query":"q"})), 400),
        (post().json(&json!({"quote":"a", "query":"\0"})), 400),
        (
            post().json(&json!({"quote":"🌱".repeat(4097), "query":"q"})),
            400,
        ),
        (
            post().json(&json!({"quote":"a", "query":"x".repeat(4097)})),
            400,
        ),
        (
            post().json(&json!({"quote":"x".repeat(128*1024), "query":"q"})),
            413,
        ),
    ] {
        assert_eq!(req.send().await.unwrap().status().as_u16(), expected);
    }
    assert_eq!(provider.count(), 0);
    let response = post().json(&valid).send().await.unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(response.headers()["cache-control"], "no-store");
    assert_eq!(
        response.json::<Value>().await.unwrap(),
        json!({"answer":"Completed answer"})
    );
    assert_eq!(provider.count(), 1);
    service.close().await.unwrap();
    let (service, c) = serve(
        provider.clone(),
        HttpAccess::externally_secured(None).unwrap(),
    )
    .await;
    let response = client
        .post(format!(
            "http://{}/v1/conversations/{}/investigate",
            service.address, c.id
        ))
        .header("X-Forwarded-For", "127.0.0.1")
        .json(&valid)
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 403);
    assert_eq!(provider.count(), 1);
    service.close().await.unwrap();
}

#[tokio::test]
async fn investigate_http_only_returns_ids_of_offered_persisted_results() {
    use exec_agent::storage::JsonConversationStore;
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let parent = conversation(FakeProvider::new(vec![answer()]), vec![]);
    complete(parent.submit("question".into()).unwrap()).await;
    let mut record = parent.record();
    let names = ["read_file", "inspect_file", "shell", "edit_file"];
    record.messages.push(Message::Assistant {
        id: new_id(),
        text: String::new(),
        status: MessageStatus::Completed,
        calls: names
            .iter()
            .map(|&name| ToolCall {
                name: name.into(),
                id: format!("call-{name}"),
                arguments: json!({"path":"not-to-be-duplicated"})
                    .as_object()
                    .unwrap()
                    .clone(),
            })
            .collect(),
    });
    let ids = names.map(|name| {
        let id = new_id();
        record.messages.push(Message::Tool {
            id: id.clone(),
            call_id: format!("call-{name}"),
            text: "recorded result".into(),
            details: None,
            outcome: if name == "edit_file" {
                ToolOutcome::Denied
            } else {
                ToolOutcome::Completed
            },
        });
        id
    });
    let id = record.id.clone();
    store.save(record).await.unwrap();
    let referenced = || {
        response(vec![
            ProviderEvent::Text("**Answer**\n\nExec-Result-Refs: R2 R1 R2".into()),
            ProviderEvent::Done,
        ])
    };
    let provider = FakeProvider::new(vec![referenced(), referenced()]);
    let manager = AgentManager::open(store, |_| (provider.clone(), vec![]))
        .await
        .unwrap();
    let c = manager.get(&id).unwrap();
    let before = c.record();
    let service = start_service(ServiceOptions {
        manager: manager.clone(),
        provider: provider.clone(),
        access: http_access(),
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let body = reqwest::Client::builder()
        .no_proxy()
        .build()
        .unwrap()
        .post(format!(
            "http://{}/v1/conversations/{id}/investigate",
            service.address
        ))
        .bearer_auth(API_TOKEN)
        .json(&json!({"quote":"passage", "query":"why?"}))
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap()
        .json::<Value>()
        .await
        .unwrap();
    assert_eq!(
        body,
        json!({"answer":"**Answer**", "referencedResults":[ids[0], ids[2]]})
    );
    assert_eq!(c.record(), before);
    {
        let requests = provider.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert!(requests[0].tools.is_empty());
        let prompt = &requests[0].instructions;
        assert!(
            prompt.contains("R1: shell (result 2)") && prompt.contains("R2: read_file (result 4)")
        );
        assert!(!prompt.contains("R3:") && !prompt.contains("not-to-be-duplicated"));
        assert!(ids.iter().all(|id| !prompt.contains(id)));
    }
    let client = client::AgentClient::new(service.address).unwrap();
    let fork: ConversationSnapshot = serde_json::from_value(
        client
            .call(
                "POST",
                &format!("/v1/conversations/{id}/fork"),
                Some(
                    json!({"investigation":{"quote":"passage", "query":"why?", "temporary":true}}),
                ),
            )
            .await
            .unwrap(),
    )
    .unwrap();
    let session = manager.get(&fork.id).unwrap();
    let done = until(&session, |s| {
        s.operation.as_ref().is_some_and(|op| !op.state.active())
    })
    .await;
    let path = format!("/v1/conversations/{}", fork.id);
    let full = client.call("GET", &path, None).await.unwrap();
    let page = client
        .call("GET", &format!("{path}/sync"), None)
        .await
        .unwrap();
    assert_eq!(full["referencedResults"], body["referencedResults"]);
    assert_eq!(
        page["snapshot"]["referencedResults"],
        body["referencedResults"]
    );
    assert_eq!(done.messages.last().unwrap().text(), "**Answer**");
    assert!(
        serde_json::to_value(session.record())
            .unwrap()
            .get("referencedResults")
            .is_none()
    );
    let promoted = client
        .call("POST", &format!("{path}/promote"), Some(json!({})))
        .await
        .unwrap();
    assert!(promoted.get("referencedResults").is_none());
    assert_eq!(promoted["messages"], full["messages"]);
    assert_eq!(promoted["operation"], full["operation"]);
    assert_eq!(promoted["id"], fork.id);
    assert_eq!(provider.count(), 2);
    assert_eq!(c.record(), before);
    service.close().await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn investigate_rejects_nonterminal_or_oversize_answers_and_cancels_stalled_work() {
    let provider = FakeProvider::new(vec![
        response(vec![ProviderEvent::Text("partial".into())]),
        response(vec![
            ProviderEvent::Text("commentary".into()),
            ProviderEvent::Continue,
        ]),
        response(vec![
            ProviderEvent::Text("x".repeat(32768)),
            ProviderEvent::Text("!".into()),
        ]),
        response(vec![ProviderEvent::TextSnapshot("x".repeat(32769))]),
        response(vec![ProviderEvent::Text(" ".into()), ProviderEvent::Done]),
        script(|_| Box::pin(futures_util::stream::pending())),
        script(|_| Box::pin(futures_util::stream::pending())),
    ]);
    let c = conversation(provider.clone(), vec![]);
    let before = c.record();
    for _ in 0..5 {
        assert!(matches!(
            c.investigate("a", "b", CancellationToken::new()).await,
            Err(Error::Provider(_))
        ));
    }
    assert_eq!(
        c.investigate("a", "b", CancellationToken::new()).await,
        Err(Error::Provider(ProviderFailure::Timeout))
    );
    let stalled = c.investigate("a", "b", CancellationToken::new());
    tokio::pin!(stalled);
    assert!(futures_util::poll!(&mut stalled).is_pending());
    c.dispose().unwrap();
    assert_eq!(stalled.await, Err(Error::Cancelled));
    assert!(
        provider
            .requests
            .lock()
            .unwrap()
            .iter()
            .all(|r| r.cancel.is_cancelled())
    );
    assert_eq!(c.record(), before);
}

#[tokio::test]
async fn investigate_disconnect_and_shutdown_release_uncooperative_streams() {
    let entered = [CancellationToken::new(), CancellationToken::new()];
    let provider = FakeProvider::new(
        entered
            .iter()
            .map(|started| {
                let started = started.clone();
                script(move |_| {
                    started.cancel();
                    Box::pin(futures_util::stream::pending())
                })
            })
            .collect(),
    );
    let (service, c) = serve(provider.clone(), http_access()).await;
    let before = c.record();
    let client = reqwest::Client::builder().no_proxy().build().unwrap();
    let url = format!(
        "http://{}/v1/conversations/{}/investigate",
        service.address, c.id
    );
    let post = || {
        client
            .post(&url)
            .bearer_auth(API_TOKEN)
            .json(&json!({"quote":"passage", "query":"why?"}))
            .send()
    };
    let first = tokio::spawn(post());
    tokio::time::timeout(Duration::from_secs(2), entered[0].cancelled())
        .await
        .unwrap();
    let second = tokio::spawn(post());
    tokio::time::timeout(Duration::from_secs(2), entered[1].cancelled())
        .await
        .unwrap();
    assert_eq!(post().await.unwrap().status(), 503);
    first.abort();
    assert!(first.await.unwrap_err().is_cancelled());
    let tokens: Vec<_> = provider
        .requests
        .lock()
        .unwrap()
        .iter()
        .map(|r| r.cancel.clone())
        .collect();
    tokio::time::timeout(Duration::from_secs(2), tokens[0].cancelled())
        .await
        .unwrap();
    assert!(!tokens[1].is_cancelled());
    tokio::time::timeout(Duration::from_secs(2), service.close())
        .await
        .unwrap()
        .unwrap();
    assert!(tokens[1].is_cancelled());
    let _ = second.await.unwrap(); // TCP may close before the interruption response is delivered.
    assert_eq!(c.record(), before);
}
