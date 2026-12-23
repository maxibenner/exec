//! Isolated protocol/authentication regressions, not live-service verification.
#[path = "openai/audio.rs"]
mod audio;
mod support;
use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use exec_agent::{
    Error, ProviderFailure, Result,
    core::*,
    providers::{
        HttpResponse,
        credential_store::DeepSeekCredentials,
        openai::{
            OpenAIProvider,
            auth::{Authentication, CLIENT_ID, Session, verify_identity},
            transport::{Endpoint, Request, Transport},
        },
    },
};
use futures_util::{future::BoxFuture, stream};
use serde_json::{Value, json};
use std::{
    os::unix::fs::PermissionsExt,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};
use tokio_util::sync::CancellationToken;
struct Fake {
    requests: Mutex<Vec<Request>>,
    send: Arc<dyn Fn(Request) -> BoxFuture<'static, Result<HttpResponse>> + Send + Sync>,
}
impl Fake {
    fn new<F, Fut>(f: F) -> Arc<Self>
    where
        F: Fn(Request) -> Fut + Send + Sync + 'static,
        Fut: std::future::Future<Output = Result<HttpResponse>> + Send + 'static,
    {
        Arc::new(Self {
            requests: Mutex::new(vec![]),
            send: Arc::new(move |r| Box::pin(f(r))),
        })
    }
}
#[async_trait]
impl Transport for Fake {
    async fn send(&self, request: Request, _: CancellationToken) -> Result<HttpResponse> {
        self.requests.lock().unwrap().push(request.clone());
        (self.send)(request).await
    }
}
fn response(value: Value) -> HttpResponse {
    HttpResponse {
        request_id: None,
        status: 200,
        content_type: Some("application/json".into()),
        body: Box::pin(stream::iter([Ok(bytes::Bytes::from(value.to_string()))])),
    }
}
fn image_input(format: image::ImageFormat) -> ImageInput {
    let mut bytes = std::io::Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 2)
        .write_to(&mut bytes, format)
        .unwrap();
    ImageInput {
        media_type: format.to_mime_type().into(),
        base64: base64::engine::general_purpose::STANDARD.encode(bytes.into_inner()),
    }
}
fn image_edit() -> ImageGeneration {
    ImageGeneration {
        prompt: "Combine these images in order".into(),
        transparent_background: false,
        input_images: vec![
            image_input(image::ImageFormat::Png),
            image_input(image::ImageFormat::Jpeg),
        ],
    }
}
fn wire(events: Vec<Value>) -> HttpResponse {
    let text = events
        .into_iter()
        .map(|v| format!("data: {v}\n\n"))
        .collect::<String>();
    raw_wire(text)
}
fn raw_wire(body: impl Into<bytes::Bytes>) -> HttpResponse {
    HttpResponse {
        request_id: None,
        status: 200,
        content_type: Some("text/event-stream".into()),
        body: Box::pin(stream::iter([Ok(body.into())])),
    }
}
fn access(account: &str) -> String {
    format!(
        "{}.{}.synthetic",
        B64.encode(br#"{"alg":"RS256"}"#),
        B64.encode(
            json!({"https://api.openai.com/auth":{"chatgpt_account_id":account}}).to_string()
        )
    )
}
fn session(expired: bool) -> Session {
    Session {
        access_token: access("synthetic-account"),
        refresh_token: "synthetic-refresh".into(),
        account_id: "synthetic-account".into(),
        subject: "synthetic-subject".into(),
        expires_at: if expired {
            1
        } else {
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs()
                + 3600
        },
        requires_reconnect: false,
    }
}
fn save(path: &std::path::Path, value: &Session) {
    std::fs::write(
        path,
        json!({"deepseek":{"apiKey":"synthetic-deepseek"},"openai":value}).to_string(),
    )
    .unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
}
fn phased_message(id: &str, phase: Value, text: &str) -> Value {
    json!({"id":id,"type":"message","role":"assistant","status":"completed",
        "phase":phase,"content":[{"type":"output_text","text":text}]})
}

#[tokio::test]
async fn current_catalog_models_preserve_metadata_routing_and_reasoning_efforts() {
    use futures_util::StreamExt;

    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let entries = [
        (
            "gpt-6.3-astra",
            "GPT-6.3-Astra",
            272_000,
            "low",
            Some("low"),
        ),
        (
            "gpt-6.2-astra",
            "GPT-6.2 Astra",
            272_000,
            "persistent",
            None,
        ),
        ("gpt-6.2-sol", "GPT-6.2 Sol", 500_000, "ultra", None),
    ];
    let efforts = [
        "low",
        "medium",
        "high",
        "xhigh",
        "max",
        "ultra",
        "persistent",
    ];
    // Synthetic public metadata only; no recorded account responses or credentials.
    let mut catalog: Vec<Value> = entries
        .iter()
        .map(|(slug, name, limit, default, _)| {
            json!({
                "slug": slug, "display_name": name, "visibility": "list",
                "context_window": limit, "input_modalities": ["text", "image"],
                "default_reasoning_level": default,
                "supported_reasoning_levels": efforts.iter().map(|effort| json!({"effort": effort})).collect::<Vec<_>>()
            })
        })
        .collect();
    catalog.push(json!({"slug": "hidden-model", "visibility": "hide"}));
    let transport = Fake::new(move |request| {
        let catalog = catalog.clone();
        async move {
            match request.endpoint {
                Endpoint::Models => Ok(response(json!({"models": catalog}))),
                Endpoint::Responses => Ok(wire(vec![
                    json!({"type":"response.output_text.delta","delta":"Ready"}),
                    json!({"type":"response.completed","response":{"status":"completed","output":[
                        phased_message("reply", json!("final_answer"), "Ready")
                    ]}}),
                ])),
                _ => panic!("unexpected authentication or provider request"),
            }
        }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = Arc::new(OpenAIProvider::new(auth, transport.clone()));
    let registry =
        exec_agent::providers::ProviderRegistry::new("openai", vec![("openai".into(), provider)])
            .unwrap();
    let models = registry.models(CancellationToken::new()).await.unwrap();
    assert_eq!(models.len(), entries.len());
    for (model, (slug, name, limit, _, expected_default)) in models.iter().zip(entries) {
        assert_eq!(model.id, format!("openai/{slug}"));
        assert_eq!(model.provider.as_deref(), Some("openai"));
        assert_eq!(model.name, name);
        assert_eq!(model.context_window, Some(limit));
        assert_eq!(model.default_effort.as_deref(), expected_default);
        assert_eq!(model.accepts_images, Some(true));
        assert_eq!(
            model
                .efforts
                .iter()
                .map(|effort| effort.id.as_str())
                .collect::<Vec<_>>(),
            ["low", "medium", "high", "xhigh", "max"]
        );
        registry
            .prepare_model(&model.id, CancellationToken::new())
            .await
            .unwrap();
        assert_eq!(registry.context_window(&model.id), Some(limit));
        assert!(
            registry
                .accepts_images(&model.id, CancellationToken::new())
                .await
                .unwrap()
        );
        for effort in [None, Some("max"), Some("xhigh")] {
            let request = ProviderRequest {
                model: model.id.clone(),
                message_ids: vec![new_id()],
                incomplete_message_ids: Default::default(),
                messages: vec![ContextMessage::User {
                    text: "Hello".into(),
                }],
                images: Default::default(),
                audio: Default::default(),
                audio_admissions: Default::default(),
                instructions: String::new(),
                effort: effort.map(str::to_owned),
                provider_state: None,
                tools: vec![],
                cancel: CancellationToken::new(),
            };
            let events: Vec<_> = registry.stream(request).collect().await;
            assert!(events.iter().all(Result::is_ok));
            assert!(
                events
                    .iter()
                    .any(|event| matches!(event, Ok(ProviderEvent::Text(text)) if text == "Ready"))
            );
            assert!(
                events
                    .iter()
                    .any(|event| matches!(event, Ok(ProviderEvent::Done)))
            );
            let body: Value = {
                let requests = transport.requests.lock().unwrap();
                let sent = requests.last().unwrap();
                assert!(matches!(sent.endpoint, Endpoint::Responses));
                serde_json::from_str(sent.body.as_ref().unwrap()).unwrap()
            };
            assert_eq!(body["model"], slug);
            assert_eq!(
                body.get("reasoning"),
                effort.map(|effort| json!({"effort": effort})).as_ref()
            );
            assert_eq!(body["stream"], true);
            assert_eq!(body["store"], false);
        }
    }
    // Preparation/image checks reuse fetched metadata, with no extra discovery or retries.
    assert_eq!(
        transport.requests.lock().unwrap().len(),
        1 + entries.len() * 3
    );
}

#[tokio::test]
async fn held_responses_stream_signals_activity_between_visible_text_and_argument_bytes() {
    use exec_agent::tools::create_show_file_tool;
    use tokio::sync::{mpsc, oneshot};

    let root = support::directory();
    let (send, mut receive) = mpsc::unbounded_channel::<(Value, oneshot::Sender<()>)>();
    let held = Mutex::new(Some(HttpResponse {
        request_id: None,
        status: 200,
        content_type: Some("text/event-stream".into()),
        body: Box::pin(async_stream::stream! {
            while let Some((event, consumed)) = receive.recv().await {
                yield Ok(format!("data: {event}\n\n").into());
                // The runner applied this event and is polling for the next chunk.
                consumed.send(()).unwrap();
            }
        }),
    }));
    let transport = Fake::new(move |request| {
        let reply = match request.endpoint {
            Endpoint::Models => {
                response(json!({"models":[{"slug":"test","context_window":100000}]}))
            }
            Endpoint::Responses => held.lock().unwrap().take().expect("unexpected retry"),
            _ => panic!("unexpected request"),
        };
        async move { Ok(reply) }
    });
    let auth = Authentication::open(
        root.path().join("unused.json"),
        Some(json!(session(false)).to_string()),
        transport.clone(),
    )
    .await
    .unwrap();
    let mut options = support::options(
        Arc::new(OpenAIProvider::new(auth, transport)),
        vec![create_show_file_tool(true)],
    );
    options.model = "test".into();
    let chat = Conversation::new(options, None).unwrap();
    let run = chat.submit("Illustrate".into()).unwrap();
    let snapshot_after = async |event: Value| {
        let (ack, consumed) = oneshot::channel();
        send.send((event, ack)).unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(5), consumed)
            .await
            .unwrap()
            .unwrap();
        let snapshot = chat.subscribe().0;
        assert!(snapshot.active_tool_call_id.is_none() && snapshot.active_tool_name.is_none());
        assert!(snapshot.approval.is_none() && snapshot.resources.is_empty());
        assert!(
            matches!(snapshot.messages.as_slice(), [Message::User { .. }, Message::Assistant { calls, status: MessageStatus::Streaming, .. }] if calls.is_empty())
        );
        snapshot
    };
    let added = |index, item: Value| json!({"type":"response.output_item.added","output_index":index,"item":item});
    let done = |index, item: Value| json!({"type":"response.output_item.done","output_index":index,"item":item});
    let text_delta = |text| json!({"type":"response.output_text.delta","delta":text});
    snapshot_after(added(0, json!({"id":"message","type":"message","role":"assistant","phase":"commentary","status":"in_progress"}))).await;
    let prose = snapshot_after(text_delta("First paragraph.")).await;
    assert!(!prose.generating_tool_arguments);
    let wire = serde_json::to_value(&prose).unwrap();
    assert!(wire.get("responseGap").is_none());
    assert!(
        !serde_json::from_value::<ConversationSnapshot>(wire)
            .unwrap()
            .response_gap
    );

    let (_, mut updates) = chat.subscribe();
    let gap = snapshot_after(done(
        0,
        json!({"id":"message","type":"message","role":"assistant","status":"completed"}),
    ))
    .await;
    assert_eq!(gap.messages.last().unwrap().text(), "First paragraph.");
    assert!(gap.response_gap && !gap.generating_tool_arguments);
    assert!(
        matches!(updates.try_recv().as_deref(), Ok(ServiceEvent::Runtime { snapshot: Some(s), .. }) if s.response_gap)
    );
    assert_eq!(serde_json::to_value(&gap).unwrap()["responseGap"], true);

    let call = json!({"type":"function_call","id":"draft","call_id":"not-executing","name":"show_file","arguments":""});
    let drafting = snapshot_after(added(1, call.clone())).await;
    assert!(!drafting.response_gap && drafting.generating_tool_arguments);
    assert_eq!(drafting.messages, gap.messages);
    assert!(
        matches!(updates.try_recv().as_deref(), Ok(ServiceEvent::Runtime { snapshot: Some(s), .. }) if s.generating_tool_arguments)
    );
    // The first argument byte doesn't re-publish the same phase. Even a complete
    // function item is not executable without a successful response envelope.
    snapshot_after(json!({"type":"response.function_call_arguments.delta","output_index":1,"item_id":"draft","delta":"{"})).await;
    let mut complete_call = call;
    complete_call["arguments"] = json!("{\"html\":\"private argument\"}");
    assert_eq!(snapshot_after(done(1, complete_call)).await, drafting);
    assert!(matches!(
        updates.try_recv(),
        Err(mpsc::error::TryRecvError::Empty)
    ));

    let resumed = snapshot_after(text_delta(" More text.")).await;
    assert!(!resumed.response_gap && !resumed.generating_tool_arguments);
    let reasoning = snapshot_after(added(2, json!({"type":"reasoning","id":"private-item","summary":[{"type":"summary_text","text":"private-reasoning"}]}))).await;
    assert!(reasoning.response_gap && !reasoning.generating_tool_arguments);
    assert_eq!(reasoning.messages, resumed.messages);
    assert!(snapshot_after(text_delta("\n")).await.response_gap);
    let resumed = snapshot_after(text_delta("Ready.")).await;
    assert!(!resumed.response_gap);
    assert_eq!(
        resumed.messages.last().unwrap().text(),
        "First paragraph. More text.\nReady."
    );
    let last = snapshot_after(done(
        3,
        phased_message("next", json!("commentary"), "Ready."),
    ))
    .await;
    assert!(last.response_gap);
    assert!(chat.cancel(&run.operation_id));
    assert!(!chat.snapshot().response_gap);
    assert_eq!(
        support::complete(run).await.state,
        OperationState::Interrupted
    );
    assert!(support::outcomes(&chat).is_empty());
}

#[tokio::test]
async fn steering_commentary_continues_through_tools_to_final_and_replays_phase() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let signal = entered.clone();
    let held = release.clone();
    let requests = Arc::new(AtomicUsize::new(0));
    let count = requests.clone();
    // Hold the response inside its tool arguments so an observer can reconnect
    // after the paragraph, but before any call has finalized or executed.
    let arguments_gate = CancellationToken::new();
    let gate = arguments_gate.clone();
    let tool_output = vec![
        json!({"id":"reasoning","type":"reasoning","encrypted_content":"retained-reasoning"}),
        phased_message("tool-preamble", json!("commentary"), "About to act"),
        json!({"type":"function_call","id":"fc","call_id":"action","name":"change","arguments":"{}","status":"completed"}),
    ];
    let transport = Fake::new(move |request| {
        let signal = signal.clone();
        let held = held.clone();
        let count = count.clone();
        let tool_output = tool_output.clone();
        let gate = gate.clone();
        async move {
            if matches!(request.endpoint, Endpoint::Models) {
                return Ok(response(
                    json!({"models":[{"slug":"test","context_window":100000}]}),
                ));
            }
            assert!(matches!(request.endpoint, Endpoint::Responses));
            let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
            let input = body["input"].as_array().unwrap();
            let step = count.fetch_add(1, Ordering::SeqCst);
            assert_eq!(
                body["tools"],
                if step == 4 {
                    json!([])
                } else {
                    json!([{"type":"function","name":"change","description":"Test effect","parameters":{"type":"object"},"strict":true}])
                }
            );
            if step > 0 {
                assert!(
                    input
                        .iter()
                        .any(|i| i["role"] == "user" && i["content"] == "Change direction")
                );
            }
            if step > 1 {
                assert!(
                    input
                        .iter()
                        .any(|i| i["id"] == "progress" && i["phase"] == "commentary")
                );
            }
            let output = match step {
                0 => {
                    signal.cancel();
                    held.cancelled().await;
                    vec![phased_message(
                        "initial",
                        json!("final_answer"),
                        "Initial answer",
                    )]
                }
                1 => {
                    // Phase arrives on the added item, not repeated on done or the
                    // response envelope. Item completion must not settle the turn.
                    let mut done =
                        phased_message("progress", Value::Null, "Progress after steering");
                    done.as_object_mut().unwrap().remove("phase");
                    return Ok(wire(vec![
                        json!({"type":"response.output_item.added","output_index":0,"item":{
                            "id":"progress","type":"message","role":"assistant","status":"in_progress","phase":"commentary"}}),
                        json!({"type":"response.output_text.delta","delta":"Progress after steering"}),
                        json!({"type":"response.output_item.done","output_index":0,"item":done}),
                        json!({"type":"response.completed","response":{"status":"completed","output":[]}}),
                    ]));
                }
                2 => {
                    use futures_util::StreamExt;
                    let mut partial = wire(vec![
                        json!({"type":"response.output_text.delta","delta":"About to act"}),
                        json!({"type":"response.function_call_arguments.delta","delta":"{"}),
                    ]);
                    let end = wire(vec![
                        json!({"type":"response.function_call_arguments.delta","delta":"}"}),
                        json!({"type":"response.completed","response":{"status":"completed","output":tool_output}}),
                    ]);
                    partial.body = Box::pin(
                        partial.body.chain(
                            stream::once(async move {
                                gate.cancelled().await;
                                end.body
                            })
                            .flatten(),
                        ),
                    );
                    return Ok(partial);
                }
                3 => {
                    assert!(
                        input.iter().any(
                            |i| i["type"] == "function_call_output" && i["call_id"] == "action"
                        )
                    );
                    vec![
                        phased_message("last-progress", json!("commentary"), "Checking results"),
                        phased_message("final", json!("final_answer"), "Actual final answer"),
                    ]
                }
                4 => {
                    // Removing the current definition must not flatten saved output.
                    assert!(
                        input
                            .windows(tool_output.len())
                            .any(|items| items == tool_output.as_slice())
                    );
                    assert!(input.contains(&json!({
                        "type":"function_call_output","call_id":"action","output":"done"
                    })));
                    vec![phased_message("continued", json!("final_answer"), "Done")]
                }
                _ => panic!("unexpected inference or retry"),
            };
            Ok(wire(vec![
                json!({"type":"response.completed","response":{"status":"completed","output":output}}),
            ]))
        }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = Arc::new(OpenAIProvider::new(auth, transport));
    let effects = Arc::new(AtomicUsize::new(0));
    let count = effects.clone();
    let mut options = support::options(
        provider.clone(),
        vec![support::tool(None, move |_| {
            count.fetch_add(1, Ordering::SeqCst);
            async { Ok("done".into()) }
        })],
    );
    options.model = "test".into();
    let conversation = Conversation::new(options, None).unwrap();
    let run = conversation.submit("Original task".into()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    conversation
        .steer(&run.operation_id, "Change direction".into())
        .unwrap();
    release.cancel();
    support::until(&conversation, |s| s.generating_tool_arguments).await;
    let (reconnected, _) = conversation.subscribe();
    assert!(reconnected.generating_tool_arguments && reconnected.active_tool_call_id.is_none());
    assert!(
        matches!(reconnected.messages.last(), Some(Message::Assistant { text, calls, status: MessageStatus::Streaming, .. }) if text == "About to act" && calls.is_empty())
    );
    assert_eq!(effects.load(Ordering::SeqCst), 0);
    arguments_gate.cancel();
    assert_eq!(
        support::complete(run).await.state,
        OperationState::Completed
    );
    assert!(!conversation.snapshot().generating_tool_arguments);
    assert_eq!(requests.load(Ordering::SeqCst), 4);
    assert_eq!(effects.load(Ordering::SeqCst), 1);
    let record = conversation.record();
    record.validate().unwrap();
    assert!(
        matches!(record.messages.last(), Some(Message::Assistant { text, .. }) if text == "Actual final answer")
    );
    let state = record.provider_state.clone().unwrap();
    assert!(state.to_string().contains("last-progress"));
    assert!(state.to_string().contains("final_answer"));
    // Existing flattened transcripts still retain phase on a fork.
    let ids: Vec<_> = record.messages.iter().map(|m| m.id().to_owned()).collect();
    let mut messages = context(&record.messages);
    if let Some(ContextMessage::Assistant { text, .. }) = messages.last_mut() {
        *text = "Checking resultsActual final answer".into();
    }
    let forked = provider
        .fork_state(state.clone(), &ids, &messages)
        .unwrap()
        .unwrap();
    assert!(forked.to_string().contains("last-progress"));

    let mut options = support::options(provider, vec![]);
    options.model = "test".into();
    let restored = Conversation::new(options, Some(record)).unwrap();
    assert_eq!(restored.record().provider_state, Some(state));
    assert_eq!(
        support::complete(restored.submit("Continue without tools".into()).unwrap())
            .await
            .state,
        OperationState::Completed
    );
    assert_eq!(requests.load(Ordering::SeqCst), 5);
    assert_eq!(effects.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn commentary_needs_a_completed_envelope_and_unmarked_text_is_not_a_heuristic() {
    for (phase, terminal, expected) in [
        (None, Some("completed"), OperationState::Completed),
        (
            Some(Value::Null),
            Some("completed"),
            OperationState::Completed,
        ),
        (
            Some(json!("final_answer")),
            Some("completed"),
            OperationState::Completed,
        ),
        (
            Some(json!("unknown")),
            Some("completed"),
            OperationState::Failed,
        ),
        (Some(json!("commentary")), None, OperationState::Failed),
        (
            Some(json!("commentary")),
            Some("incomplete"),
            OperationState::Failed,
        ),
        (
            Some(json!("commentary")),
            Some("failed"),
            OperationState::Failed,
        ),
    ] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(false));
        let transport = Fake::new(move |request| {
            let phase = phase.clone();
            async move {
                if matches!(request.endpoint, Endpoint::Models) {
                    return Ok(response(
                        json!({"models":[{"slug":"test","context_window":100000}]}),
                    ));
                }
                assert!(matches!(request.endpoint, Endpoint::Responses));
                let mut item = phased_message("message", Value::Null, "I am still working on this");
                if let Some(phase) = phase {
                    item["phase"] = phase;
                } else {
                    item.as_object_mut().unwrap().remove("phase");
                }
                // Undocumented channel metadata is not a phase substitute.
                item["channel"] = json!("commentary");
                let mut events =
                    vec![json!({"type":"response.output_item.done","output_index":0,"item":item})];
                if let Some(status) = terminal {
                    events.push(json!({"type":"response.completed","response":{"status":status,"output":[]}}));
                }
                Ok(wire(events))
            }
        });
        let auth = Authentication::open(path, None, transport.clone())
            .await
            .unwrap();
        let provider = Arc::new(OpenAIProvider::new(auth, transport.clone()));
        let mut options = support::options(provider, vec![]);
        options.model = "test".into();
        let conversation = Conversation::new(options, None).unwrap();
        assert_eq!(
            support::complete(conversation.submit("Task".into()).unwrap())
                .await
                .state,
            expected
        );
        assert_eq!(
            transport
                .requests
                .lock()
                .unwrap()
                .iter()
                .filter(|r| matches!(r.endpoint, Endpoint::Responses))
                .count(),
            1
        );
    }
}

#[tokio::test]
async fn automatic_titles_use_valid_openai_requests_without_polluting_chat_context() {
    let root = support::directory();
    let workspace = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|request| async move {
        if matches!(request.endpoint, Endpoint::Models) {
            return Ok(response(
                json!({"models":[{"slug":"test","context_window":10000}]}),
            ));
        }
        assert!(matches!(request.endpoint, Endpoint::Responses));
        let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
        let input = body["input"].as_array().unwrap();
        let content = input.last().unwrap()["content"].as_str().unwrap();
        let text = if let Ok(fields) = serde_json::from_str::<Value>(content) {
            assert_eq!(input.len(), 1);
            assert_eq!(body["tools"], json!([]));
            match fields["latest_user_message"].as_str().unwrap() {
                "Plan a garden" => {
                    assert_eq!(fields["current_title"], "");
                    "Vegetable Garden Plan"
                }
                "Now plan a trip" => {
                    assert_eq!(fields["current_title"], "Vegetable Garden Plan");
                    "Weekend Travel Plan"
                }
                _ => panic!("Unexpected title request"),
            }
        } else {
            assert!(matches!(content, "Plan a garden" | "Now plan a trip"));
            assert!(!body["input"].to_string().contains("latest_user_message"));
            assert!(!body["input"].to_string().contains("Vegetable Garden Plan"));
            "Completed answer"
        };
        Ok(wire(vec![
            json!({"type":"response.completed","response":{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":text}]}]}}),
        ]))
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = Arc::new(OpenAIProvider::new(auth, transport.clone()));
    let manager = exec_agent::manager::AgentManager::default();
    let conversation = manager
        .create(ConversationOptions::new(
            provider,
            "test",
            workspace.path().to_str().unwrap(),
        ))
        .await
        .unwrap();
    for (message, title) in [
        ("Plan a garden", "Vegetable Garden Plan"),
        ("Now plan a trip", "Weekend Travel Plan"),
    ] {
        let operation = support::complete(
            manager
                .submit(&conversation.id, message.into())
                .await
                .unwrap(),
        )
        .await;
        assert_eq!(operation.state, OperationState::Completed);
        assert_eq!(
            conversation.snapshot().metadata.title.as_deref(),
            Some(title)
        );
    }
    assert_eq!(conversation.snapshot().messages.len(), 4);
    let requests = transport.requests.lock().unwrap();
    let inference: Vec<_> = requests
        .iter()
        .filter(|r| matches!(r.endpoint, Endpoint::Responses))
        .map(|r| serde_json::from_str::<Value>(r.body.as_ref().unwrap()).unwrap())
        .collect();
    assert_eq!(inference.len(), 4);
    assert_ne!(
        inference[0]["prompt_cache_key"],
        inference[1]["prompt_cache_key"]
    );
    assert_ne!(
        inference[0]["prompt_cache_key"],
        inference[2]["prompt_cache_key"]
    );
}

#[tokio::test]
async fn rotating_refresh_is_single_flight_and_persists_before_releasing_credentials() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(true));
    let check = path.clone();
    let transport = Fake::new(move |request| {
        let path = check.clone();
        async move {
            assert!(matches!(request.endpoint, Endpoint::Token));
            let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
            assert_eq!(saved["openai"]["requiresReconnect"], true);
            assert!(request.body.unwrap().contains("grant_type=refresh_token"));
            Ok(response(
                json!({"access_token":access("synthetic-account"),"refresh_token":"rotated-once","expires_in":3600}),
            ))
        }
    });
    let auth = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    let (a, b) = tokio::join!(
        auth.credentials(CancellationToken::new()),
        auth.credentials(CancellationToken::new())
    );
    assert_eq!(a.unwrap().refresh_token, "rotated-once");
    assert_eq!(b.unwrap().refresh_token, "rotated-once");
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    let deepseek = DeepSeekCredentials::open(path.clone(), None).await.unwrap();
    deepseek.set(Some("updated-deepseek".into())).await.unwrap();
    let reopened = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    assert_eq!(
        reopened
            .credentials(CancellationToken::new())
            .await
            .unwrap()
            .refresh_token,
        "rotated-once"
    );
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    auth.settle().await;
    reopened.settle().await;
}
#[tokio::test]
async fn present_malformed_refresh_tokens_never_fall_back_to_the_consumed_token() {
    for refresh in [
        None,
        Some(Value::Null),
        Some(json!(42)),
        Some(json!(false)),
        Some(json!([])),
        Some(json!({})),
        Some(json!("")),
        Some(json!("invalid token")),
    ] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(true));
        let mut value = json!({"access_token":access("synthetic-account"),"expires_in":3600});
        let absent = refresh.is_none();
        if let Some(refresh) = refresh {
            value["refresh_token"] = refresh;
        }
        let transport = Fake::new(move |_| {
            let value = value.clone();
            async move { Ok(response(value)) }
        });
        let auth = Authentication::open(path.clone(), None, transport.clone())
            .await
            .unwrap();
        let result = auth.credentials(CancellationToken::new()).await;
        if absent {
            assert_eq!(result.unwrap().refresh_token, "synthetic-refresh");
        } else {
            assert!(matches!(
                result,
                Err(Error::Provider(ProviderFailure::Authentication))
            ));
            assert!(auth.credentials(CancellationToken::new()).await.is_err());
        }
        let reopened = Authentication::open(path.clone(), None, transport.clone())
            .await
            .unwrap();
        assert_eq!(reopened.connection().blocked, !absent);
        assert_eq!(
            reopened.credentials(CancellationToken::new()).await.is_ok(),
            absent
        );
        let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        assert_eq!(saved["openai"]["requiresReconnect"], !absent);
        assert_eq!(transport.requests.lock().unwrap().len(), 1);
        auth.settle().await;
        reopened.settle().await;
    }
}

#[tokio::test]
async fn independent_authentication_owners_reload_under_shared_ownership() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(true));
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let e = entered.clone();
    let r = release.clone();
    let transport = Fake::new(move |request| {
        let entered = e.clone();
        let release = r.clone();
        async move {
            if matches!(request.endpoint, Endpoint::Revoke) {
                assert!(request.body.unwrap().contains("token=shared-rotation"));
                return Ok(response(json!({})));
            }
            assert!(matches!(request.endpoint, Endpoint::Token));
            entered.cancel();
            release.cancelled().await;
            Ok(response(
                json!({"access_token":access("synthetic-account"),"refresh_token":"shared-rotation","expires_in":3600}),
            ))
        }
    });
    let first = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    let second = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    let a = {
        let auth = first.clone();
        tokio::spawn(async move { auth.credentials(CancellationToken::new()).await })
    };
    entered.cancelled().await;
    let b = {
        let auth = second.clone();
        tokio::spawn(async move { auth.credentials(CancellationToken::new()).await })
    };
    // A provider lease must not block the other provider's field updates.
    let deepseek = DeepSeekCredentials::open(path.clone(), None).await.unwrap();
    deepseek
        .set(Some("updated-during-refresh".into()))
        .await
        .unwrap();
    assert!(!b.is_finished());
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    release.cancel();
    assert_eq!(a.await.unwrap().unwrap().refresh_token, "shared-rotation");
    assert_eq!(b.await.unwrap().unwrap().refresh_token, "shared-rotation");
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    // A stale owner must not return a removed session or revoke an old token.
    first.disconnect().await.unwrap();
    assert!(second.credentials(CancellationToken::new()).await.is_err());
    let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert!(saved.get("openai").is_none());
    assert_eq!(saved["deepseek"]["apiKey"], "updated-during-refresh");
    assert_eq!(transport.requests.lock().unwrap().len(), 2);
    first.settle().await;
    second.settle().await;
}

// Subprocess fixtures receive only a temporary path and synthetic credentials.
#[tokio::test]
async fn refresh_ownership_fixture() {
    let Some(path) = std::env::var_os("EXEC_TEST_REFRESH_OWNER_PATH") else {
        return;
    };
    let path = std::path::PathBuf::from(path);
    let root = path.parent().unwrap().to_owned();
    let crash = std::env::var_os("EXEC_TEST_REFRESH_OWNER_CRASH").is_some();
    let transport = Fake::new(move |request| {
        let root = root.clone();
        async move {
            assert!(matches!(request.endpoint, Endpoint::Token));
            tokio::fs::write(root.join("claimed"), b"ready")
                .await
                .unwrap();
            if crash {
                std::process::exit(0);
            }
            wait_for_fixture_file(&root.join("release")).await;
            Ok(response(
                json!({"access_token":access("synthetic-account"),"refresh_token":"process-rotation","expires_in":3600}),
            ))
        }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    assert_eq!(
        auth.credentials(CancellationToken::new())
            .await
            .unwrap()
            .refresh_token,
        "process-rotation"
    );
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    auth.settle().await;
}
async fn wait_for_fixture_file(path: &std::path::Path) {
    tokio::time::timeout(std::time::Duration::from_secs(10), async {
        while !path.exists() {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
}
#[tokio::test]
async fn shared_credentials_exclude_other_processes_and_keep_crash_markers() {
    for crash in [false, true] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(true));
        let transport = Fake::new(|_| async { panic!("a second owner reused a rotating token") });
        // Load stale credentials before the other process claims its refresh.
        let auth = Authentication::open(path.clone(), None, transport.clone())
            .await
            .unwrap();
        let mut command = tokio::process::Command::new(std::env::current_exe().unwrap());
        command
            .args(["--exact", "refresh_ownership_fixture", "--nocapture"])
            .env_clear()
            .env("EXEC_TEST_REFRESH_OWNER_PATH", &path)
            .kill_on_drop(true);
        if crash {
            command.env("EXEC_TEST_REFRESH_OWNER_CRASH", "1");
        }
        let mut child = command.spawn().unwrap();
        wait_for_fixture_file(&root.path().join("claimed")).await;
        assert!(auth.credentials(CancellationToken::new()).await.is_err());
        let deepseek = DeepSeekCredentials::open(path.clone(), None).await.unwrap();
        deepseek
            .set(Some("shared-process-update".into()))
            .await
            .unwrap();
        tokio::fs::write(root.path().join("release"), b"ready")
            .await
            .unwrap();
        assert!(
            tokio::time::timeout(std::time::Duration::from_secs(10), child.wait())
                .await
                .unwrap()
                .unwrap()
                .success()
        );
        let result = auth.credentials(CancellationToken::new()).await;
        if crash {
            assert!(result.is_err());
            assert!(auth.connection().blocked);
        } else {
            assert_eq!(result.unwrap().refresh_token, "process-rotation");
        }
        let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        assert_eq!(saved["openai"]["requiresReconnect"], crash);
        assert_eq!(saved["deepseek"]["apiKey"], "shared-process-update");
        assert!(transport.requests.lock().unwrap().is_empty());
        auth.settle().await;
    }
}

#[tokio::test]
async fn ambiguous_refresh_blocks_reuse_across_restart_and_environment_never_rotates() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(true));
    let transport = Fake::new(|_| async { Err(Error::Provider(ProviderFailure::Transport)) });
    let auth = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    assert!(auth.credentials(CancellationToken::new()).await.is_err());
    assert!(auth.credentials(CancellationToken::new()).await.is_err());
    let reopened = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    assert!(
        reopened
            .credentials(CancellationToken::new())
            .await
            .is_err()
    );
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    assert!(reopened.connection().blocked);
    let external = Authentication::open(
        path,
        Some(serde_json::to_string(&session(true)).unwrap()),
        transport.clone(),
    )
    .await
    .unwrap();
    assert!(
        external
            .credentials(CancellationToken::new())
            .await
            .is_err()
    );
    assert!(external.disconnect().await.is_err());
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    auth.settle().await;
    reopened.settle().await;
    external.settle().await;
}
#[tokio::test]
async fn cancellation_detaches_from_rotation_but_shutdown_waits_for_its_persistence() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(true));
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let e = entered.clone();
    let r = release.clone();
    let transport = Fake::new(move |_| {
        let e = e.clone();
        let r = r.clone();
        async move {
            e.cancel();
            r.cancelled().await;
            Ok(response(
                json!({"access_token":access("synthetic-account"),"refresh_token":"retained-after-cancel","expires_in":3600}),
            ))
        }
    });
    let auth = Authentication::open(path.clone(), None, transport)
        .await
        .unwrap();
    let cancel = CancellationToken::new();
    let task = {
        let auth = auth.clone();
        let cancel = cancel.clone();
        tokio::spawn(async move { auth.credentials(cancel).await })
    };
    entered.cancelled().await;
    cancel.cancel();
    assert!(matches!(task.await.unwrap(), Err(Error::Cancelled)));
    let settle = {
        let auth = auth.clone();
        tokio::spawn(async move { auth.settle().await })
    };
    tokio::task::yield_now().await;
    assert!(!settle.is_finished());
    release.cancel();
    settle.await.unwrap();
    let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert_eq!(saved["openai"]["refreshToken"], "retained-after-cancel");
    assert_eq!(saved["openai"]["requiresReconnect"], false);
}
#[tokio::test]
async fn responses_keep_encrypted_context_private_and_failures_never_release_calls() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let count = Arc::new(AtomicUsize::new(0));
    let c = count.clone();
    let transport = Fake::new(move |request| {
        let n = c.fetch_add(1, Ordering::SeqCst);
        async move {
            if matches!(request.endpoint, Endpoint::Models) {
                return Ok(response(
                    json!({"models":[{"slug":"test","context_window":1000,"input_modalities":["text","image"]}]}),
                ));
            }
            assert!(matches!(request.endpoint, Endpoint::Responses));
            let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
            assert_eq!(body["store"], false);
            assert_eq!(body["include"], json!(["reasoning.encrypted_content"]));
            if n == 1 {
                Ok(wire(vec![
                    json!({"type":"response.output_text.delta","delta":"partial"}),
                    json!({"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","encrypted_content":"opaque-never-in-ui"},{"type":"message","content":[{"type":"output_text","text":"Final answer"}]}],"usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15}}}),
                ]))
            } else {
                assert!(
                    body["input"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .any(|v| v["encrypted_content"] == "opaque-never-in-ui")
                );
                Ok(wire(vec![
                    json!({"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"never-run","name":"change","arguments":"{}"}}),
                    json!({"type":"response.incomplete","response":{"status":"incomplete"}}),
                ]))
            }
        }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let p = Arc::new(OpenAIProvider::new(auth, transport));
    let mut options = support::options(
        p,
        vec![support::tool(None, |_| async {
            panic!("unfinished call executed")
        })],
    );
    options.model = "test".into();
    let conversation = Conversation::new(options, None).unwrap();
    assert_eq!(
        support::complete(conversation.submit("hello".into()).unwrap())
            .await
            .state,
        OperationState::Completed
    );
    assert_eq!(conversation.snapshot().messages[1].text(), "Final answer");
    assert_eq!(conversation.snapshot().context_usage.unwrap().limit, 1000);
    assert!(
        !serde_json::to_string(&conversation.snapshot())
            .unwrap()
            .contains("opaque-never-in-ui")
    );
    assert_eq!(
        support::complete(conversation.submit("again".into()).unwrap())
            .await
            .state,
        OperationState::Failed
    );
    assert!(support::outcomes(&conversation).is_empty());
}
async fn assert_response_failure(
    reply: HttpResponse,
    failure: ProviderFailure,
    partial_text: Option<&str>,
) -> Value {
    use futures_util::StreamExt;
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let status = reply.status;
    let reply = Mutex::new(Some(reply));
    let transport = Fake::new(move |request| {
        assert!(matches!(request.endpoint, Endpoint::Responses));
        let reply = reply
            .lock()
            .unwrap()
            .take()
            .expect("Responses must not retry");
        async move { Ok(reply) }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    let request = ProviderRequest {
        model: "test".into(),
        message_ids: vec![new_id()],
        incomplete_message_ids: Default::default(),
        messages: vec![ContextMessage::User {
            text: "synthetic user content".into(),
        }],
        images: Default::default(),
        audio: Default::default(),
        audio_admissions: Default::default(),
        instructions: String::new(),
        effort: None,
        provider_state: None,
        tools: vec![],
        cancel: CancellationToken::new(),
    };
    let mut events: Vec<_> = provider.stream(request).collect().await;
    // Only incremental text may escape a failed response, never calls, final
    // snapshots, opaque metadata, or Done. Only checked error fields may escape.
    let error = events.pop().unwrap().unwrap_err();
    assert_eq!(
        events,
        partial_text
            .map(|text| Ok(ProviderEvent::Text(text.into())))
            .into_iter()
            .collect::<Vec<_>>()
    );
    let display = error.to_string();
    let diagnostic = DiagnosticFailure::from(&error);
    let wire = serde_json::to_value(&diagnostic).unwrap();
    assert_eq!(
        serde_json::from_value::<DiagnosticFailure>(wire.clone()).unwrap(),
        diagnostic
    );
    assert_eq!(wire["reason"], json!(failure));
    for private in [
        "synthetic-private",
        "synthetic-account",
        "synthetic-subject",
        "synthetic-refresh",
        "never-release",
        "sk-test",
        "example.invalid",
    ] {
        assert!(!format!("{wire} {display} {error:?}").contains(private));
    }
    let requests = transport.requests.lock().unwrap();
    assert_eq!(requests.len(), 1);
    let id = requests[0].client_request_id.unwrap();
    let detail = &wire["detail"];
    if failure != ProviderFailure::EmptyResponse {
        for field in ["message", "code", "param", "request_id"] {
            if let Some(value) = detail[field].as_str() {
                assert!(display.contains(value), "missing {field} from display");
            }
        }
        assert!(display.contains(&format!("HTTP {status}")));
        assert_eq!(detail["status"], status);
        assert_eq!(detail["client_request_id"], json!(id));
    }
    detail.clone()
}

#[tokio::test]
async fn completed_empty_and_reasoning_only_responses_are_failures_not_noops() {
    for event_type in ["response.completed", "response.done"] {
        for output in [
            json!([]),
            json!([{"type":"reasoning","encrypted_content":"synthetic opaque reasoning"}]),
        ] {
            assert_response_failure(
                wire(vec![json!({"type":event_type,"response":{
                    "status":"completed","output":output,
                    "usage":{"input_tokens":10,"output_tokens":5,"total_tokens":15}
                }})]),
                ProviderFailure::EmptyResponse,
                None,
            )
            .await;
        }
    }
    // A streamed delta does not make an explicitly empty final output complete.
    assert_response_failure(
        wire(vec![
            json!({"type":"response.output_text.delta","delta":"synthetic partial"}),
            json!({"type":"response.completed","response":{"status":"completed","output":[]}}),
        ]),
        ProviderFailure::EmptyResponse,
        Some("synthetic partial"),
    )
    .await;
}

#[tokio::test]
async fn response_failure_events_withhold_staged_calls_and_metadata() {
    for (event_type, status) in [
        ("response.incomplete", "incomplete"),
        ("response.failed", "failed"),
        ("error", "failed"),
        ("response.completed", "failed"),
        ("response.done", "incomplete"),
        ("response.done", "failed"),
    ] {
        let incomplete = status == "incomplete";
        let mut response = json!({"status":status,"request_id":"req-1234"});
        if incomplete {
            response["incomplete_details"] = json!({"reason":"max_output_tokens"});
        } else {
            response["error"] = json!({"code":"context_length_exceeded","param":"input[1].content", "message":"Reduce the number of input tokens.","debug":"synthetic-private"});
        }
        let detail = assert_response_failure(
            wire(vec![
                json!({"type":"response.output_text.delta","delta":"synthetic partial"}),
                json!({"type":"response.output_item.done","output_index":0,"item":{
                    "type":"function_call","call_id":"never-release","name":"shell","arguments":"{}"
                }}),
                json!({"type":event_type,"response":response}),
            ]),
            if incomplete {
                ProviderFailure::IncompleteResponse
            } else {
                ProviderFailure::Request
            },
            Some("synthetic partial"),
        )
        .await;
        assert_eq!(detail["kind"], "rejection");
        assert_eq!(detail["event"], event_type);
        assert_eq!(detail["request_id"], "req-1234");
        if incomplete {
            assert_eq!(detail["code"], "max_output_tokens");
        } else {
            assert_eq!(detail["code"], "context_length_exceeded");
            assert_eq!(detail["message"], "Reduce the number of input tokens.");
            assert_eq!(detail["param"], "input[1].content");
        }
    }
}

#[tokio::test]
async fn provider_codes_and_http_rejections_are_correlated_without_private_content() {
    let detail = assert_response_failure(wire(vec![json!({"type":"error", "code":"new_safe_code", "message":"Model temporarily unavailable.","request_id":"req_01"})]), ProviderFailure::FailedResponse, None).await;
    assert_eq!(detail["code"], "new_safe_code");
    assert_eq!(detail["request_id"], "req_01");
    assert_eq!(detail["message"], "Model temporarily unavailable.");
    let mut reply = response(
        json!({"error":{"code":"insufficient_quota", "message":"Quota exhausted. See https://example.invalid/login?token=sk-test", "param":"model", "extra":"synthetic-private"},"account":"synthetic-account"}),
    );
    reply.status = 429;
    reply.request_id = Some("req_429".into());
    let detail = assert_response_failure(reply, ProviderFailure::Quota, None).await;
    assert_eq!(detail["message"], "Quota exhausted.");
    assert_eq!(detail["request_id"], "req_429");
    assert_eq!(detail["param"], "model");
    assert_eq!(detail["code"], "insufficient_quota");
    let mut reply = response(
        json!({"error":{"message":"Bad credential synthetic-refresh", "code":"synthetic-subject", "param":"synthetic-account", "request_id":"sk-test"}}),
    );
    reply.status = 401;
    let detail = assert_response_failure(reply, ProviderFailure::Authentication, None).await;
    assert_eq!(detail["kind"], "http_status");
    let detail = assert_response_failure(wire(vec![json!({"type":"error", "error":{"message":"Contact synthetic-private@example.invalid", "code":"invalid_prompt"}})]), ProviderFailure::Request, None).await;
    assert!(detail.get("message").is_none());
    assert_eq!(detail["code"], "invalid_prompt");
}

#[tokio::test]
async fn response_eof_framing_and_content_type_failures_are_distinct() {
    assert_response_failure(wire(vec![]), ProviderFailure::StreamEnded, None).await;
    assert_response_failure(
        wire(vec![
            json!({"type":"response.output_text.delta","delta":"synthetic partial"}),
            json!({"type":"response.output_item.done","output_index":0,"item":{
                "type":"function_call","call_id":"never-release","name":"shell","arguments":"{}"
            }}),
        ]),
        ProviderFailure::StreamEnded,
        Some("synthetic partial"),
    )
    .await;
    // An unterminated SSE event is not dispatched or treated as EOF completion.
    assert_response_failure(
        raw_wire("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n"),
        ProviderFailure::StreamEnded,
        None,
    )
    .await;
    for body in [
        b"data: {synthetic malformed JSON}\n\n".as_slice(),
        b"data: \xff\n\n".as_slice(),
        b"data: \xff".as_slice(),
    ] {
        assert_response_failure(raw_wire(body), ProviderFailure::MalformedResponse, None).await;
    }
    assert_response_failure(
        response(json!({"unrelated":"synthetic-private"})),
        ProviderFailure::UnexpectedContentType,
        None,
    )
    .await;
    // Keep size limits and ordinary shape validation generic.
    assert_response_failure(
        raw_wire(format!("data: {}\n\n", "x".repeat(5 * 1024 * 1024))),
        ProviderFailure::Response,
        None,
    )
    .await;
    assert_response_failure(
        wire(vec![json!({"type":"response.completed","response":{
            "status":"completed","output":{}
        }})]),
        ProviderFailure::Response,
        None,
    )
    .await;
}

#[tokio::test]
async fn missing_response_content_type_still_requires_a_valid_completed_stream() {
    for (content_type, completed, expected) in [
        (None, true, OperationState::Completed),
        (None, false, OperationState::Failed),
        (Some("text/html"), true, OperationState::Failed),
        (
            Some("Text/Event-Stream; charset=utf-8"),
            true,
            OperationState::Completed,
        ),
    ] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(false));
        let transport = Fake::new(move |request| async move {
            if matches!(request.endpoint, Endpoint::Models) {
                return Ok(response(
                    json!({"models":[{"slug":"test","context_window":1000}]}),
                ));
            }
            assert!(matches!(request.endpoint, Endpoint::Responses));
            let mut events = vec![json!({"type":"response.output_text.delta","delta":"OK"})];
            if completed {
                events.push(json!({"type":"response.completed","response":{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"OK"}]}]}}));
            }
            let mut result = wire(events);
            result.content_type = content_type.map(str::to_owned);
            Ok(result)
        });
        let auth = Authentication::open(path, None, transport.clone())
            .await
            .unwrap();
        let provider = Arc::new(OpenAIProvider::new(auth, transport.clone()));
        let mut options = support::options(provider, vec![]);
        options.model = "test".into();
        let conversation = Conversation::new(options, None).unwrap();
        let operation = support::complete(conversation.submit("hello".into()).unwrap()).await;
        assert_eq!(
            operation.state, expected,
            "Content type {content_type:?}, completed={completed}: {operation:?}"
        );
        assert_eq!(
            transport
                .requests
                .lock()
                .unwrap()
                .iter()
                .filter(|r| matches!(r.endpoint, Endpoint::Responses))
                .count(),
            1
        );
    }
}

#[test]
fn oidc_signature_and_claims_are_verified_with_an_isolated_generated_key() {
    // OpenSSL is a test-fixture generator only, not an application dependency.
    let root = support::directory();
    let key = root.path().join("test.pem");
    let status = std::process::Command::new("openssl")
        .args(["genrsa", "-out"])
        .arg(&key)
        .arg("2048")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .unwrap();
    assert!(status.success());
    let modulus = std::process::Command::new("openssl")
        .args(["rsa", "-in"])
        .arg(&key)
        .args(["-modulus", "-noout"])
        .output()
        .unwrap();
    assert!(modulus.status.success());
    let hex = String::from_utf8(modulus.stdout).unwrap();
    let hex = hex.trim().strip_prefix("Modulus=").unwrap();
    let n: Vec<u8> = (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect();
    let jwks = json!({"keys":[{"kid":"test","kty":"RSA","alg":"RS256","use":"sig","n":B64.encode(n),"e":"AQAB"}]});
    let claims = json!({"iss":"https://auth.openai.com","aud":CLIENT_ID,"exp":1000,"nbf":1,"nonce":"nonce","sub":"synthetic-subject"});
    let signed = format!(
        "{}.{}",
        B64.encode(json!({"alg":"RS256","kid":"test"}).to_string()),
        B64.encode(claims.to_string())
    );
    let input = root.path().join("input");
    std::fs::write(&input, &signed).unwrap();
    let signature = std::process::Command::new("openssl")
        .args(["dgst", "-sha256", "-sign"])
        .arg(key)
        .arg(input)
        .output()
        .unwrap();
    assert!(signature.status.success());
    let jwt = format!("{signed}.{}", B64.encode(signature.stdout));
    assert_eq!(
        verify_identity(&jwt, "nonce", &jwks, 10).unwrap().0,
        "synthetic-subject"
    );
    assert!(verify_identity(&jwt, "wrong", &jwks, 10).is_err());
    assert!(verify_identity(&jwt, "nonce", &jwks, 1000).is_err());
    let altered = jwt.replacen(".", ".x", 1);
    assert!(verify_identity(&altered, "nonce", &jwks, 10).is_err());
}

#[tokio::test]
async fn openai_services_and_compaction_use_separate_context_and_keep_only_compaction_items() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|request| async move {
        match request.endpoint {
            Endpoint::Usage => Ok(response(
                json!({"rate_limit":{"primary_window":{"used_percent":25.0,"limit_window_seconds":18000,"reset_at":1900000000}}}),
            )),
            Endpoint::Images => {
                let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
                assert_eq!(
                    body,
                    json!({
                        "model": "gpt-image-2",
                        "prompt": "small cat",
                        "background": "transparent",
                        "quality": "auto",
                        "size": "auto",
                    })
                );
                Ok(response(
                    json!({"data":[{"b64_json":image_input(image::ImageFormat::Png).base64}]}),
                ))
            }
            Endpoint::Responses => {
                let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
                let output = if body["tool_choice"] == "required" {
                    assert_eq!(body["tools"][0]["type"], "web_search");
                    json!([{"type":"web_search_call","status":"completed","action":{"sources":[{"title":"Source","url":"https://example.com/"}]}},{"type":"message","content":[{"type":"output_text","text":"Sourced answer"}]}])
                } else if body["input"].as_array().unwrap().last().unwrap()["type"]
                    == "compaction_trigger"
                {
                    json!([{"type":"compaction","encrypted_content":"opaque-summary"},{"type":"function_call","call_id":"must-not-execute","name":"change","arguments":"{}"}])
                } else {
                    let input = body["input"].as_array().unwrap();
                    assert_eq!(input.len(), 2);
                    assert_eq!(input[0]["encrypted_content"], "opaque-summary");
                    assert_eq!(input[1]["content"], "new input");
                    json!([{"type":"message","content":[{"type":"output_text","text":"After compaction"}]}])
                };
                Ok(wire(vec![
                    json!({"type":"response.completed","response":{"status":"completed","output":output}}),
                ]))
            }
            _ => panic!("Unexpected provider request"),
        }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let p = OpenAIProvider::new(auth, transport.clone());
    let search = p
        .search_web("test", "public query".into(), CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(search.sources[0].url, "https://example.com/");
    assert_eq!(
        p.account_usage("openai", CancellationToken::new())
            .await
            .unwrap()
            .windows[0]
            .used_percent,
        25.0
    );
    assert!(
        !p.generate_image(
            ImageGeneration {
                prompt: "small cat".into(),
                transparent_background: true,
                input_images: vec![],
            },
            CancellationToken::new()
        )
        .await
        .unwrap()
        .bytes
        .is_empty()
    );
    let mut request = ProviderRequest {
        model: "test".into(),
        message_ids: vec![new_id(), new_id()],
        incomplete_message_ids: Default::default(),
        messages: vec![
            ContextMessage::User {
                text: "original".into(),
            },
            ContextMessage::Assistant {
                text: "answer".into(),
                calls: vec![],
            },
        ],
        images: Default::default(),
        audio: Default::default(),
        audio_admissions: Default::default(),
        instructions: String::new(),
        effort: None,
        provider_state: None,
        tools: vec![],
        cancel: CancellationToken::new(),
    };
    let compacted = p.compact(request.clone()).await.unwrap();
    assert_eq!(compacted["prefix"]["output"].as_array().unwrap().len(), 1);
    assert!(!compacted.to_string().contains("must-not-execute"));
    request.provider_state = Some(compacted);
    request.message_ids.push(new_id());
    request.messages.push(ContextMessage::User {
        text: "new input".into(),
    });
    use futures_util::StreamExt;
    let events: Vec<_> = p.stream(request).collect().await;
    assert!(events.iter().all(Result::is_ok));
    assert!(matches!(events.last(), Some(Ok(ProviderEvent::Done))));
    assert_eq!(transport.requests.lock().unwrap().len(), 5);
}

#[tokio::test]
async fn image_edits_route_to_image_provider_preserve_order_and_decode_response() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let input = image_edit();
    let expected = json!({
        "model": "gpt-image-2",
        "prompt": input.prompt,
        "background": "opaque",
        "quality": "auto",
        "size": "auto",
        "images": [
            {"image_url": format!("data:image/png;base64,{}", input.input_images[0].base64)},
            {"image_url": format!("data:image/jpeg;base64,{}", input.input_images[1].base64)},
        ],
    });
    let encoded = image_input(image::ImageFormat::Png).base64;
    let expected_bytes = base64::engine::general_purpose::STANDARD
        .decode(&encoded)
        .unwrap();
    let transport = Fake::new(move |request| {
        let expected = expected.clone();
        let encoded = encoded.clone();
        async move {
            assert!(matches!(request.endpoint, Endpoint::ImageEdits));
            assert_eq!(request.access, Some(access("synthetic-account")));
            assert_eq!(request.account.as_deref(), Some("synthetic-account"));
            let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
            assert_eq!(body, expected);
            Ok(response(json!({"data":[{"b64_json":encoded}]})))
        }
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    assert_eq!(provider.max_image_generation_inputs(), 5);
    let chat = support::FakeProvider::new(vec![]);
    let registry = exec_agent::providers::ProviderRegistry::new(
        "chat",
        vec![
            ("chat".into(), chat.clone()),
            ("openai".into(), Arc::new(provider)),
        ],
    )
    .unwrap();
    assert_eq!(registry.max_image_generation_inputs(), 5);
    assert_eq!(
        registry.image_generation_provider_id().as_deref(),
        Some("openai")
    );
    assert_eq!(
        registry
            .generate_image(input, CancellationToken::new())
            .await
            .unwrap()
            .bytes,
        expected_bytes
    );
    assert_eq!(transport.requests.lock().unwrap().len(), 1);
    assert_eq!(chat.count(), 0);
}

#[test]
fn image_generation_input_limit_is_zero_without_image_provider() {
    let chat = support::FakeProvider::new(vec![]);
    assert_eq!(chat.max_image_generation_inputs(), 0);
    let registry =
        exec_agent::providers::ProviderRegistry::new("chat", vec![("chat".into(), chat)]).unwrap();
    assert_eq!(registry.max_image_generation_inputs(), 0);
}

#[tokio::test]
async fn image_edits_reject_excess_inputs_before_authentication_or_transport() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(true));
    let transport = Fake::new(|_| async { panic!("excess image inputs must not send a request") });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    let mut input = image_edit();
    input.input_images = vec![image_input(image::ImageFormat::Png); 6];
    assert!(matches!(
        provider
            .generate_image(input, CancellationToken::new())
            .await,
        Err(Error::Invalid(_))
    ));
    assert!(transport.requests.lock().unwrap().is_empty());
}

#[tokio::test]
async fn image_edits_cancel_during_send_or_body_without_retry() {
    for during_body in [false, true] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(false));
        let entered = CancellationToken::new();
        let signal = entered.clone();
        let transport = Fake::new(move |request| {
            let signal = signal.clone();
            async move {
                assert!(matches!(request.endpoint, Endpoint::ImageEdits));
                if during_body {
                    Ok(HttpResponse {
                        request_id: None,
                        status: 200,
                        content_type: Some("application/json".into()),
                        body: Box::pin(stream::once(async move {
                            signal.cancel();
                            std::future::pending().await
                        })),
                    })
                } else {
                    signal.cancel();
                    std::future::pending().await
                }
            }
        });
        let auth = Authentication::open(path, None, transport.clone())
            .await
            .unwrap();
        let provider = OpenAIProvider::new(auth, transport.clone());
        let cancel = CancellationToken::new();
        let result = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(
                provider.generate_image(image_edit(), cancel.clone()),
                async {
                    entered.cancelled().await;
                    cancel.cancel();
                }
            )
            .0
        })
        .await
        .unwrap();
        assert!(matches!(result, Err(Error::Cancelled)));
        assert_eq!(transport.requests.lock().unwrap().len(), 1);
        // An already-cancelled edit must not send at all.
        assert!(matches!(
            provider.generate_image(image_edit(), cancel).await,
            Err(Error::Cancelled)
        ));
        assert_eq!(transport.requests.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn image_edits_fail_without_retry_refresh_or_response_body_disclosure() {
    for status in [None, Some(200), Some(401), Some(403), Some(429), Some(503)] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(false));
        let transport = Fake::new(move |request| async move {
            assert!(matches!(request.endpoint, Endpoint::ImageEdits));
            let Some(status) = status else {
                return Err(Error::Provider(ProviderFailure::Transport));
            };
            let mut response = response(json!({"error":"synthetic-private-image-error"}));
            response.status = status;
            Ok(response)
        });
        let auth = Authentication::open(path, None, transport.clone())
            .await
            .unwrap();
        let provider = OpenAIProvider::new(auth, transport.clone());
        let error = provider
            .generate_image(image_edit(), CancellationToken::new())
            .await
            .err()
            .expect("failed edit must not succeed");
        let expected = match status {
            None => Error::Provider(ProviderFailure::Transport),
            Some(200) => Error::ProviderDetailed {
                reason: ProviderFailure::FailedResponse,
                detail: exec_agent::ProviderDiagnostic::HttpStatus {
                    status: 200,
                    client_request_id: None,
                },
            },
            Some(status) => Error::ProviderDetailed {
                reason: match status {
                    401 | 403 => ProviderFailure::Authentication,
                    429 => ProviderFailure::RateLimit,
                    _ => ProviderFailure::Transport,
                },
                detail: exec_agent::ProviderDiagnostic::HttpStatus {
                    status,
                    client_request_id: None,
                },
            },
        };
        assert_eq!(error, expected);
        assert!(!error.to_string().contains("synthetic-private-image-error"));
        assert_eq!(transport.requests.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn investigation_fork_keeps_openai_checkpoints_but_replays_import_as_plain_history() {
    use exec_agent::{manager::AgentManager, service::*};
    use support::{client::AgentClient, complete, directory, http_access};

    let root = directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|request| async move {
        if matches!(request.endpoint, Endpoint::Models) {
            return Ok(response(
                json!({"models":[{"slug":"test","context_window":1000}]}),
            ));
        }
        assert!(matches!(request.endpoint, Endpoint::Responses));
        let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
        let input = body["input"].as_array().unwrap();
        let output = if input.last().unwrap()["type"] == "compaction_trigger" {
            vec![json!({"type":"compaction","encrypted_content":"parent-summary"})]
        } else {
            let question = input
                .iter()
                .rev()
                .find(|item| item["role"] == "user")
                .unwrap()["content"]
                .as_str()
                .unwrap();
            let (reasoning, answer) = if question == "Follow up" {
                assert_eq!(input[0]["encrypted_content"], "parent-summary");
                assert!(
                    input
                        .iter()
                        .any(|item| item["encrypted_content"] == "parent-reasoning")
                );
                assert!(
                    !body["input"]
                        .to_string()
                        .contains("private-investigation-reasoning")
                );
                assert!(input.windows(2).any(|pair| pair == [
                    json!({"role":"user","content":"Selected text:\npassage\n\nQuestion:\nwhy?"}),
                    json!({"role":"assistant","content":"Investigation answer"}),
                ]));
                ("follow-up-reasoning", "Follow-up answer")
            } else if question.starts_with('{') {
                ("private-investigation-reasoning", "Investigation answer")
            } else {
                ("parent-reasoning", "Parent answer")
            };
            vec![
                json!({"type":"reasoning","encrypted_content":reasoning}),
                json!({"type":"message","content":[{"type":"output_text","text":answer}]}),
            ]
        };
        Ok(wire(vec![json!({"type":"response.completed","response":{
            "status":"completed","output":output
        }})]))
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = Arc::new(OpenAIProvider::new(auth, transport.clone()));
    let manager = Arc::new(AgentManager::default());
    let source = manager
        .create(ConversationOptions::new(
            provider.clone(),
            "test",
            root.path().to_str().unwrap(),
        ))
        .await
        .unwrap();
    for question in ["Parent history", "After compaction"] {
        assert_eq!(
            complete(source.submit(question.into()).unwrap())
                .await
                .state,
            OperationState::Completed
        );
        if question == "Parent history" {
            assert_eq!(
                complete(source.compact().unwrap()).await.state,
                OperationState::Completed
            );
        }
    }
    let parent = source.record();
    let answer = source
        .investigate("passage", "why?", CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(answer, "Investigation answer");
    let count = transport.requests.lock().unwrap().len();
    let service = start_service(ServiceOptions {
        manager: manager.clone(),
        provider,
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
        access: http_access(),
    })
    .await
    .unwrap();
    let snapshot = AgentClient::new(service.address)
        .unwrap()
        .call(
            "POST",
            &format!("/v1/conversations/{}/fork", source.id),
            Some(json!({
                "investigation": {"quote":"passage", "query":"why?", "answer":answer}
            })),
        )
        .await
        .unwrap();
    assert_eq!(transport.requests.lock().unwrap().len(), count);
    let fork = manager.get(snapshot["id"].as_str().unwrap()).unwrap();
    assert_eq!(fork.record().provider_state, parent.provider_state);
    assert_eq!(
        complete(fork.submit("Follow up".into()).unwrap())
            .await
            .state,
        OperationState::Completed
    );
    assert_eq!(source.record(), parent);
    service.close().await.unwrap();
}

#[tokio::test]
async fn idle_and_active_forks_keep_compaction_without_replaying_omitted_live_work() {
    use exec_agent::{
        manager::AgentManager, providers::ProviderRegistry, storage::JsonConversationStore,
    };

    for pending_tool in [false, true] {
        let root = support::directory();
        let workspace = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(false));
        let entered = CancellationToken::new();
        let signal = entered.clone();
        let transport = Fake::new(move |request| {
            let entered = signal.clone();
            async move {
                if matches!(request.endpoint, Endpoint::Models) {
                    return Ok(response(
                        json!({"models":[{"slug":"test","context_window":1000}]}),
                    ));
                }
                assert!(matches!(request.endpoint, Endpoint::Responses));
                let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
                let input = body["input"].as_array().unwrap();
                if input.last().unwrap()["type"] == "compaction_trigger" {
                    return Ok(wire(vec![json!({"type":"response.completed","response":{
                        "status":"completed","output":[{"type":"compaction","encrypted_content":"saved-summary"}]
                    }})]));
                }
                let question = input
                    .iter()
                    .rev()
                    .find(|item| item["role"] == "user")
                    .unwrap()["content"]
                    .as_str()
                    .unwrap();
                if question != "Original lengthy history" {
                    assert_eq!(input[0]["encrypted_content"], "saved-summary");
                    assert!(
                        !body["input"]
                            .to_string()
                            .contains("Original lengthy history")
                    );
                }
                if matches!(question, "Short idle question" | "Short active question") {
                    assert!(
                        input
                            .iter()
                            .any(|item| item["encrypted_content"] == "retained-reasoning")
                    );
                    assert!(!body["input"].to_string().contains("omitted-live-work"));
                }
                if question == "Hold source" {
                    if pending_tool {
                        return Ok(wire(vec![json!({"type":"response.completed","response":{
                            "status":"completed","output":[
                                {"type":"reasoning","encrypted_content":"omitted-live-work"},
                                {"type":"function_call","call_id":"omitted-live-work","name":"change","arguments":"{}"}
                            ],"usage":{"input_tokens":350,"output_tokens":10,"total_tokens":360}
                        }})]));
                    }
                    return Ok(HttpResponse {
                        request_id: None,
                        status: 200,
                        content_type: Some("text/event-stream".into()),
                        body: Box::pin(async_stream::try_stream! {
                            yield bytes::Bytes::from("data: {\"type\":\"response.output_text.delta\",\"delta\":\"omitted-live-work\"}\n\n");
                            entered.cancel();
                            std::future::pending::<()>().await;
                        }),
                    });
                }
                let tokens = if question.starts_with("Short ") {
                    365
                } else {
                    360
                };
                Ok(wire(vec![json!({"type":"response.completed","response":{
                    "status":"completed","output":[
                        {"type":"reasoning","encrypted_content":"retained-reasoning"},
                        {"type":"message","content":[{"type":"output_text","text":"Completed answer"}]}
                    ],"usage":{"input_tokens":tokens-10,"output_tokens":10,"total_tokens":tokens}
                }})]))
            }
        });
        let auth = Authentication::open(path, None, transport.clone())
            .await
            .unwrap();
        let provider = Arc::new(
            ProviderRegistry::new(
                "openai",
                vec![(
                    "openai".into(),
                    Arc::new(OpenAIProvider::new(auth, transport.clone())),
                )],
            )
            .unwrap(),
        );
        let signal = entered.clone();
        let tools = vec![support::tool(Some("Review"), move |context| {
            let entered = signal.clone();
            async move {
                entered.cancel();
                context.cancel.cancelled().await;
                Err(Error::Cancelled)
            }
        })];
        let profile = root.path().join("profile");
        let manager =
            AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
                (provider.clone(), tools.clone())
            })
            .await
            .unwrap();
        let mut options = ConversationOptions::new(
            provider.clone(),
            "openai/test",
            workspace.path().to_str().unwrap(),
        );
        options.settings.auto_approve = false;
        options.tools = tools.clone();
        let source = manager.create(options).await.unwrap();
        assert_eq!(
            support::complete(source.submit("Original lengthy history".into()).unwrap())
                .await
                .state,
            OperationState::Completed
        );
        assert_eq!(
            support::complete(source.compact().unwrap()).await.state,
            OperationState::Completed
        );
        assert_eq!(
            support::complete(source.submit("After compaction".into()).unwrap())
                .await
                .state,
            OperationState::Completed
        );
        assert_eq!(source.snapshot().context_usage.unwrap().tokens, 360);
        let original = source.record();
        let idle_fork = manager
            .fork(&source.id, provider.clone(), tools.clone())
            .await
            .unwrap();
        assert_eq!(idle_fork.record().provider_state, original.provider_state);
        assert_eq!(
            idle_fork.snapshot().context_usage,
            source.snapshot().context_usage
        );
        assert_eq!(
            support::complete(idle_fork.submit("Short idle question".into()).unwrap())
                .await
                .state,
            OperationState::Completed
        );
        assert_eq!(idle_fork.snapshot().context_usage.unwrap().tokens, 365);
        assert_eq!(source.record(), original);

        let run = source.submit("Hold source".into()).unwrap();
        if pending_tool {
            support::approval(&source).await;
        } else {
            tokio::time::timeout(std::time::Duration::from_secs(3), entered.cancelled())
                .await
                .unwrap();
        }
        assert_eq!(source.snapshot().context_usage.unwrap().tokens, 360);
        let original = source.record();
        let fork = manager
            .fork(&source.id, provider.clone(), tools.clone())
            .await
            .unwrap();
        fork.record().validate().unwrap();
        let fork_state = fork.record().provider_state.unwrap();
        assert_eq!(
            fork_state["contexts"]["openai"]["prefix"],
            original.provider_state.as_ref().unwrap()["contexts"]["openai"]["prefix"]
        );
        assert!(fork_state.to_string().contains("retained-reasoning"));
        assert!(!fork_state.to_string().contains("omitted-live-work"));
        assert!(
            !serde_json::to_string(&fork.snapshot())
                .unwrap()
                .contains("omitted-live-work")
        );
        assert_eq!(source.record(), original);
        assert!(source.cancel(&run.operation_id));
        assert_eq!(
            support::complete(run).await.state,
            OperationState::Interrupted
        );
        manager.close().await.unwrap();

        let manager =
            AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
                (provider.clone(), tools.clone())
            })
            .await
            .unwrap();
        let fork = manager.get(&fork.id).unwrap();
        assert_eq!(fork.record().provider_state, Some(fork_state));
        assert_eq!(
            support::complete(fork.submit("Short active question".into()).unwrap())
                .await
                .state,
            OperationState::Completed
        );
        let usage = fork.snapshot().context_usage.unwrap();
        assert_eq!((usage.tokens, usage.limit), (365, 1000));
        manager.close().await.unwrap();
    }
}

#[tokio::test]
async fn recovered_incomplete_reply_does_not_replay_completed_opaque_output() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|request| async move {
        if matches!(request.endpoint, Endpoint::Models) {
            return Ok(response(
                json!({"models":[{"slug":"fake","context_window":10000}]}),
            ));
        }
        Ok(wire(vec![json!({"type":"response.completed","response":{
            "status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Partial attempt"}]}]
        }})]))
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = Arc::new(OpenAIProvider::new(auth, transport.clone()));
    let c = support::conversation(provider.clone(), vec![]);
    support::complete(c.submit("first".into()).unwrap()).await;
    // Older runtimes could checkpoint opaque metadata before finalizing the reply.
    let mut record = c.record();
    let Message::Assistant { status, .. } = &mut record.messages[1] else {
        panic!()
    };
    *status = MessageStatus::Streaming;
    record.operation.as_mut().unwrap().state = OperationState::Running;
    let recovered = Conversation::new(support::options(provider, vec![]), Some(record)).unwrap();
    assert_eq!(
        support::complete(recovered.submit("Continue explicitly".into()).unwrap())
            .await
            .state,
        OperationState::Completed
    );
    let requests = transport.requests.lock().unwrap();
    let body: Value =
        serde_json::from_str(requests.last().unwrap().body.as_ref().unwrap()).unwrap();
    let text = body["input"][1]["content"].as_str().unwrap();
    assert!(
        text.contains("was interrupted before completion") && text.ends_with("Partial attempt")
    );
    assert_eq!(body["input"].as_array().unwrap().len(), 3);
}

#[tokio::test]
async fn legacy_compaction_supplements_incomplete_replies_until_recompacted() {
    use futures_util::StreamExt;
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|request| async move {
        let body: Value = serde_json::from_str(request.body.as_ref().unwrap()).unwrap();
        let output =
            if body["input"].as_array().unwrap().last().unwrap()["type"] == "compaction_trigger" {
                json!([{"type":"compaction","encrypted_content":"opaque-summary"}])
            } else {
                json!([{"type":"message","content":[{"type":"output_text","text":"answer"}]}])
            };
        Ok(wire(vec![
            json!({"type":"response.completed","response":{"status":"completed","output":output}}),
        ]))
    });
    let auth = Authentication::open(path, None, transport.clone())
        .await
        .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    let mut request = ProviderRequest {
        model: "test".into(),
        message_ids: vec![new_id(), new_id(), new_id()],
        incomplete_message_ids: Default::default(),
        messages: vec![
            ContextMessage::User {
                text: "first".into(),
            },
            ContextMessage::User {
                text: "next".into(),
            },
            ContextMessage::Assistant {
                text: "answer".into(),
                calls: vec![],
            },
        ],
        images: Default::default(),
        audio: Default::default(),
        audio_admissions: Default::default(),
        instructions: String::new(),
        effort: None,
        provider_state: None,
        tools: vec![],
        cancel: CancellationToken::new(),
    };
    let mut legacy = provider.compact(request.clone()).await.unwrap();
    legacy["prefix"]
        .as_object_mut()
        .unwrap()
        .remove("includes_incomplete");
    request.provider_state = Some(legacy);
    let failed = Message::Assistant {
        id: new_id(),
        text: "Partial attempt".into(),
        calls: vec![],
        status: MessageStatus::Failed,
    };
    request
        .incomplete_message_ids
        .insert(failed.id().to_owned());
    request.message_ids.insert(1, failed.id().to_owned());
    request.messages.insert(1, context(&[failed]).remove(0));
    request.message_ids.push(new_id());
    request.messages.push(ContextMessage::User {
        text: "new input".into(),
    });
    let events: Vec<_> = provider.stream(request.clone()).collect().await;
    assert!(events.iter().all(Result::is_ok), "{events:?}");
    let compacted = provider.compact(request.clone()).await.unwrap();
    assert_eq!(compacted["prefix"]["includes_incomplete"], true);
    request.provider_state = Some(compacted);
    request.message_ids.push(new_id());
    request.messages.push(ContextMessage::User {
        text: "latest input".into(),
    });
    let events: Vec<_> = provider.stream(request).collect().await;
    assert!(events.iter().all(Result::is_ok));
    let requests = transport.requests.lock().unwrap();
    let bodies: Vec<Value> = requests
        .iter()
        .map(|r| serde_json::from_str(r.body.as_ref().unwrap()).unwrap())
        .collect();
    for body in &bodies[1..3] {
        assert_eq!(body["input"][0]["encrypted_content"], "opaque-summary");
        assert!(
            body["input"][1]["content"]
                .as_str()
                .unwrap()
                .contains("failed before completion")
        );
        assert_eq!(body["input"][2]["content"], "new input");
    }
    assert_eq!(bodies[3]["input"].as_array().unwrap().len(), 2);
    assert_eq!(bodies[3]["input"][1]["content"], "latest input");
}

#[tokio::test]
async fn failed_refresh_intent_save_prevents_exchange_and_workspace_changes_are_rejected() {
    for storage_failure in [true, false] {
        let root = support::directory();
        let path = root.path().join("credentials.json");
        save(&path, &session(true));
        let transport = Fake::new(|_| async {
            Ok(response(
                json!({"access_token":access("different-workspace"),"refresh_token":"rotated","expires_in":3600}),
            ))
        });
        let auth = Authentication::open(path.clone(), None, transport.clone())
            .await
            .unwrap();
        if storage_failure {
            std::fs::remove_file(&path).unwrap();
            std::fs::create_dir(&path).unwrap();
        }
        assert!(auth.credentials(CancellationToken::new()).await.is_err());
        assert!(auth.credentials(CancellationToken::new()).await.is_err());
        assert_eq!(
            transport.requests.lock().unwrap().len(),
            usize::from(!storage_failure)
        );
        auth.settle().await;
    }
}
#[tokio::test]
async fn disconnect_accepts_empty_revocation_response_clears_model_cache_and_preserves_deepseek() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|request| async move {
        match request.endpoint {
            Endpoint::Models => Ok(response(
                json!({"models":[{"slug":"model","context_window":100}]}),
            )),
            Endpoint::Revoke => Ok(HttpResponse {
                request_id: None,
                status: 204,
                content_type: None,
                body: Box::pin(stream::empty()),
            }),
            _ => panic!("unexpected request"),
        }
    });
    let auth = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    provider.models(CancellationToken::new()).await.unwrap();
    assert_eq!(provider.context_window("model"), Some(100));
    provider.set_credential("openai", None).await.unwrap();
    assert_eq!(provider.context_window("model"), None);
    let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    assert!(saved.get("openai").is_none());
    assert_eq!(saved["deepseek"]["apiKey"], "synthetic-deepseek");
    assert_eq!(transport.requests.lock().unwrap().len(), 2);
}
