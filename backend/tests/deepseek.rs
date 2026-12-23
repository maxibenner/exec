#[path = "support/http.rs"]
mod http;
mod support;
use exec_agent::{
    Error, ProviderFailure as Failure,
    core::*,
    manager::AgentManager,
    providers::{DeepSeekProvider, HttpResponse},
    storage::JsonConversationStore,
    tools::create_workspace_tools,
};
use futures_util::StreamExt;
use http::*;
use serde_json::json;
use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;
#[tokio::test]
async fn concrete_non_thinking_requests_and_split_utf8_sse_framing() {
    let value = delta(json!({"role":"assistant","content":"Hello λ 🥑"}), None).to_string();
    let index = value.find('[').unwrap();
    let data = format!(
        "\u{feff}: keepalive\r\nretry: 1\r\n\r\ndata: {}\rdata: {}\r\r{}{}{}",
        &value[..index],
        &value[index..],
        event(delta(json!({}), Some("stop"))),
        event(json!({"choices":[],"usage":{"total_tokens":10}})),
        event(json!("[DONE]"))
    );
    let dropped = Arc::new(AtomicBool::new(false));
    let observed = dropped.clone();
    let t = Transport::new(move |r| {
        let data = data.clone();
        let dropped = observed.clone();
        async move {
            assert_eq!(r.path, "chat/completions");
            assert_eq!(r.key, "synthetic-test-key");
            assert_eq!(
                serde_json::from_str::<serde_json::Value>(&r.body.unwrap()).unwrap(),
                json!({"model":"deepseek-flash","stream":true,"thinking":{"type":"disabled"},"reasoning_effort":"none","stream_options":{"include_usage":true},"messages":[{"role":"user","content":"Hello"}]})
            );
            Ok(response(data, 1, true, dropped))
        }
    });
    let events = collect(&provider(t.clone()), request()).await.unwrap();
    assert_eq!(events[0], ProviderEvent::Text("Hello λ 🥑".into()));
    assert!(
        matches!(&events[1], ProviderEvent::Metadata { usage: Some(usage), .. } if usage.total_tokens == Some(10))
    );
    assert_eq!(events.last(), Some(&ProviderEvent::Done));
    assert_eq!(t.count(), 1);
    assert!(dropped.load(Ordering::SeqCst));
}
#[tokio::test]
async fn fragmented_calls_assembled_by_index_withheld_until_completion() {
    let first = CancellationToken::new();
    let release = CancellationToken::new();
    let ready = first.clone();
    let held = release.clone();
    let t = Transport::new(move |_| {
        let ready = ready.clone();
        let held = held.clone();
        async move {
            let body = async_stream::try_stream! {
                yield bytes::Bytes::from(event(delta(json!({"content":"A paragraph about Atlantis."}), None)));
                yield bytes::Bytes::from(event(delta(json!({"tool_calls":[{"index":1,"id":"second","type":"function","function":{"name":"read_file","arguments":"{\"path\":"}},{"index":0,"id":"first","type":"function","function":{"name":"list_files","arguments":"{\"path\":\""}}]}),None)));
                ready.cancel();held.cancelled().await;
                yield bytes::Bytes::from(event(delta(json!({"tool_calls":[{"index":0,"function":{"arguments":".\"}"}},{"index":1,"function":{"arguments":"\"x\",\"start_line\":1,\"end_line\":2}"}}]}),Some("tool_calls")))+&event(json!("[DONE]")));
            };
            Ok(HttpResponse {
                request_id: None,
                status: 200,
                content_type: Some("text/event-stream".into()),
                body: Box::pin(body),
            })
        }
    });
    let p = provider(t);
    let seen = Arc::new(Mutex::new(vec![]));
    let observed = seen.clone();
    let task = tokio::spawn(async move {
        let mut stream = p.stream(request());
        while let Some(event) = stream.next().await {
            observed.lock().unwrap().push(event.unwrap());
        }
    });
    first.cancelled().await;
    let public = [
        ProviderEvent::Text("A paragraph about Atlantis.".into()),
        ProviderEvent::ToolArgumentActivity,
    ];
    assert_eq!(*seen.lock().unwrap(), public);
    release.cancel();
    task.await.unwrap();
    let events = seen.lock().unwrap();
    assert_eq!(events.len(), 5);
    let completed = &events[public.len()..];
    assert!(
        matches!(&completed[0],ProviderEvent::ToolCall(c) if c.id=="first"&&c.name=="list_files"&&c.arguments["path"]==".")
    );
    assert!(
        matches!(&completed[1],ProviderEvent::ToolCall(c) if c.id=="second"&&c.arguments["end_line"]==2)
    );
}
#[tokio::test]
async fn drafting_activity_is_coalesced_across_argument_fragments() {
    let fragments = [
        json!({"index":0,"id":"draft","function":{"name":"show_","arguments":"{"}}),
        json!({"index":0,"function":{"name":"file","arguments":"\"html\":"}}),
        json!({"index":0,"function":{"arguments":"\"page\"}"}}),
        json!({"index":1,"id":"other","function":{"name":"read_file","arguments":"{\"path\":\"show_file\"}"}}),
    ];
    let mut data = String::new();
    for fragment in fragments {
        data += &event(delta(json!({"tool_calls":[fragment]}), None));
    }
    data += &event(delta(json!({}), Some("tool_calls")));
    data += &event(json!("[DONE]"));
    let t = Transport::new(move |_| {
        let data = data.clone();
        async move { Ok(wire(data)) }
    });
    let phases = collect(&provider(t), request())
        .await
        .unwrap()
        .into_iter()
        .filter(|e| matches!(e, ProviderEvent::ToolArgumentActivity))
        .count();
    assert_eq!(phases, 1);
}

#[tokio::test]
async fn large_escaped_arguments_are_framed_independently_of_tool_and_scope() {
    for name in ["edit_file", "custom_tool"] {
        let fields = json!({"scope":"workspace", "old_text":"\"".repeat(32768),"new_text":"\\".repeat(32768)});
        let mut data = event(delta(
            json!({"tool_calls":[{"index":0,"id":"c","function":{"name":name}}]}),
            None,
        ));
        let size = if name == "edit_file" {
            usize::MAX
        } else {
            8192
        };
        for chunk in fields.to_string().as_bytes().chunks(size) {
            data += &event(delta(
                json!({"tool_calls":[{"index":0,"function":{"arguments":std::str::from_utf8(chunk).unwrap()}}]}),
                None,
            ));
        }
        data += &event(delta(json!({}), Some("tool_calls")));
        data += &event(json!("[DONE]"));
        let transport = Transport::new(move |_| {
            let data = data.clone();
            async move { Ok(response(data, 8192, false, Arc::default())) }
        });
        let events = collect(&provider(transport), request()).await.unwrap();
        assert!(events.iter().any(|e| matches!(e, ProviderEvent::ToolCall(c) if c.name == name && &c.arguments == fields.as_object().unwrap())));
    }
}

async fn invalid_response(case: usize) {
    let finish = event(delta(json!({}), Some("tool_calls")));
    let done = event(json!("[DONE]"));
    let normal = event(call("{}", 0, "call-1"));
    let data = match case {
        0 => normal + &finish,
        1 => normal + &done,
        2 => normal + &event(delta(json!({}), Some("length"))) + &done,
        3 => normal + &event(delta(json!({}), Some("stop"))) + &done,
        4 => event(call("[]", 0, "call-1")) + &finish + &done,
        5 => event(call("{\"x\":1e999}", 0, "call-1")) + &finish + &done,
        6 => event(call("{}", 0, "same")) + &event(call("{}", 1, "same")) + &finish + &done,
        7 => event(call("{}", 1, "call-1")) + &finish + &done,
        8 => {
            let fragment = event(delta(
                json!({"tool_calls":[{"index":0,"function":{"arguments":" ".repeat(128 * 1024)}}]}),
                None,
            ));
            normal + &fragment.repeat(32) + &finish + &done
        }
        9 => event(json!("{malformed")),
        10 => event(delta(
            json!({"reasoning_content":"must not expose reasoning"}),
            None,
        )),
        _ => unreachable!(),
    };
    let t = Transport::new(move |_| {
        let data = data.clone();
        async move { Ok(response(data, 8192, false, Arc::default())) }
    });
    let mut stream = provider(t.clone()).stream(request());
    let mut failed = false;
    while let Some(event) = stream.next().await {
        match event {
            Ok(event) => assert!(!matches!(
                event,
                ProviderEvent::ToolCall(_) | ProviderEvent::Done
            )),
            Err(Error::Provider(_) | Error::ProviderDetailed { .. }) => {
                failed = true;
                break;
            }
            other => panic!("unexpected {other:?}"),
        }
    }
    assert!(failed);
    assert_eq!(t.count(), 1);
}
macro_rules! invalid {
    ($name:ident,$case:literal) => {
        #[tokio::test]
        async fn $name() {
            invalid_response($case).await;
        }
    };
}
invalid!(missing_sentinel, 0);
invalid!(missing_finish, 1);
invalid!(output_limit_finish, 2);
invalid!(inconsistent_stop, 3);
invalid!(invalid_arguments, 4);
invalid!(nonfinite_arguments, 5);
invalid!(duplicate_ids, 6);
invalid!(missing_index, 7);
invalid!(oversized_arguments, 8);
invalid!(malformed_event, 9);
invalid!(unexpected_thinking, 10);
#[tokio::test]
async fn malformed_utf8_and_oversized_frames_are_bounded_failures() {
    for (data, reason) in [
        (vec![255], Failure::MalformedResponse),
        (
            format!("data: {}\n\n", "x".repeat(5 * 1024 * 1024)).into_bytes(),
            Failure::Response,
        ),
    ] {
        let t = Transport::new(move |_| {
            let data = data.clone();
            async move { Ok(response(data, 8192, false, Arc::default())) }
        });
        assert_eq!(
            collect(&provider(t), request()).await.unwrap_err(),
            Error::Provider(reason)
        );
    }
}
#[tokio::test(start_paused = true)]
async fn http_failures_with_unusable_bodies_preserve_status_without_retry() {
    for (status, code) in [
        (401, Failure::Authentication),
        (402, Failure::Quota),
        (429, Failure::RateLimit),
        (500, Failure::Transport),
        (302, Failure::Transport),
        (403, Failure::Authentication),
        (408, Failure::Timeout),
        (504, Failure::Timeout),
    ] {
        let dropped = Arc::new(AtomicBool::new(false));
        let observed = dropped.clone();
        let t = Transport::new(move |_| {
            let dropped = observed.clone();
            async move {
                let mut response = response("raw secret: synthetic-test-key", 19, true, dropped);
                response.status = status;
                Ok(response)
            }
        });
        let error = collect(&provider(t.clone()), request()).await.unwrap_err();
        assert_eq!(
            error,
            Error::ProviderDetailed {
                reason: code,
                detail: exec_agent::ProviderDiagnostic::HttpStatus {
                    status,
                    client_request_id: None
                },
            }
        );
        assert!(!error.to_string().contains("synthetic-test-key"));
        assert_eq!(t.count(), 1);
        assert!(dropped.load(Ordering::SeqCst));
    }
}
#[tokio::test]
async fn deepseek_reports_checked_http_and_stream_errors_once_without_calls() {
    for status in [200, 429] {
        let transport = Transport::new(move |_| async move {
            let error = json!({"error":{"code":"rate_limit_exceeded", "message":"Try again after 25 seconds.", "param":"messages[3]", "request_id":"req_345", "extra":"private-detail"}, "billing":"private-balance"});
            if status == 200 {
                return Ok(wire(
                    event(call("{}", 0, "staged")) + &event(error) + &complete("not reached"),
                ));
            }
            let mut response = json_response(error);
            response.status = status;
            response.request_id = Some("req_header".into());
            Ok(response)
        });
        let events: Vec<_> = provider(transport.clone())
            .stream(request())
            .collect()
            .await;
        assert!(events.iter().all(|e| !matches!(
            e,
            Ok(ProviderEvent::Done | ProviderEvent::Metadata { .. } | ProviderEvent::ToolCall(_))
        )));
        let error = events.last().unwrap().as_ref().unwrap_err();
        let display = error.to_string();
        let detail = serde_json::to_value(DiagnosticFailure::from(error)).unwrap();
        assert_eq!(detail["reason"], "rate_limit");
        assert_eq!(detail["detail"]["status"], status);
        assert!(display.contains(&format!("HTTP {status}")));
        for expected in [
            "Try again after 25 seconds.",
            "messages[3]",
            "rate_limit_exceeded",
            if status == 200 {
                "req_345"
            } else {
                "req_header"
            },
        ] {
            assert!(display.contains(expected));
            assert!(detail.to_string().contains(expected));
        }
        assert!(!format!("{detail} {display} {error:?}").contains("private-"));
        assert_eq!(transport.count(), 1);
    }
}

#[tokio::test]
async fn credentials_and_account_details_are_removed_from_every_error_field() {
    for http in [false, true] {
        let transport = Transport::new(move |r| async move {
            let error = json!({"error":{"code":r.key, "param":"sk-test-redacted", "message":"Quota for alice@example.invalid was exhausted", "request_id":r.key, "token":"other-sensitive-data"}});
            if !http {
                return Ok(wire(event(error)));
            }
            let mut response = json_response(error);
            response.status = 429;
            response.request_id = Some(r.key);
            Ok(response)
        });
        let error = collect(&provider(transport.clone()), request())
            .await
            .unwrap_err();
        let detail = serde_json::to_string(&DiagnosticFailure::from(&error)).unwrap();
        for private in [
            "synthetic-test-key",
            "sk-test",
            "alice",
            "other-sensitive-data",
        ] {
            assert!(!format!("{detail} {error} {error:?}").contains(private));
        }
        assert_eq!(transport.count(), 1);
    }
}

#[tokio::test]
async fn credential_transport_errors_never_enter_runtime_verbatim() {
    let t = Transport::new(|_| async { Err(Error::Tool("raw request synthetic-test-key".into())) });
    let p = DeepSeekProvider::with_transport(
        Arc::new(|_| {
            Box::pin(async { Err(Error::Tool("private credential synthetic-test-key".into())) })
        }),
        t.clone(),
        Duration::from_secs(2),
    )
    .unwrap();
    let mut config = support::options(Arc::new(p), vec![]);
    config.model = "deepseek-flash".into();
    let c = Conversation::new(config, None).unwrap();
    assert_eq!(
        support::complete(c.submit("Hi".into()).unwrap())
            .await
            .state,
        OperationState::Failed
    );
    assert!(
        c.snapshot()
            .operation
            .unwrap()
            .error
            .unwrap()
            .contains("authentication failed")
    );
    assert!(
        !serde_json::to_string(&c.snapshot())
            .unwrap()
            .contains("synthetic-test-key")
    );
    assert_eq!(t.count(), 0);
    assert_eq!(
        collect(&provider(t.clone()), request()).await.unwrap_err(),
        Error::Provider(Failure::Transport)
    );
    assert_eq!(t.count(), 1);
}
#[tokio::test]
async fn missing_credentials_and_precancel_send_no_request() {
    let t = Transport::new(|_| async { panic!("unexpected request") });
    let missing = DeepSeekProvider::with_transport(
        Arc::new(|_| Box::pin(async { Ok(String::new()) })),
        t.clone(),
        Duration::from_secs(2),
    )
    .unwrap();
    assert_eq!(
        collect(&missing, request()).await.unwrap_err(),
        Error::Provider(Failure::Authentication)
    );
    let p = DeepSeekProvider::with_transport(
        Arc::new(|_| panic!("unexpected credentials")),
        t.clone(),
        Duration::from_secs(2),
    )
    .unwrap();
    let r = request();
    r.cancel.cancel();
    assert_eq!(collect(&p, r).await.unwrap_err(), Error::Cancelled);
    assert_eq!(t.count(), 0);
}
#[tokio::test]
async fn timeout_cancels_stalled_body_without_retry() {
    let dropped = Arc::new(AtomicBool::new(false));
    let observed = dropped.clone();
    let t = Transport::new(move |_| {
        let dropped = observed.clone();
        async move { Ok(response("", 19, true, dropped)) }
    });
    let p = DeepSeekProvider::with_transport(credentials(), t.clone(), Duration::from_millis(30))
        .unwrap();
    let error = collect(&p, request()).await.unwrap_err();
    assert!(matches!(
        error,
        Error::ProviderDetailed {
            reason: Failure::Timeout,
            ..
        }
    ));
    assert!(error.to_string().contains("reading the response"));
    assert_eq!(t.count(), 1);
    assert!(dropped.load(Ordering::SeqCst));
}
#[tokio::test]
async fn cancellation_before_headers_aborts_transport_without_retry() {
    let ready = CancellationToken::new();
    let entered = ready.clone();
    let t = Transport::new(move |_| {
        let entered = entered.clone();
        async move {
            entered.cancel();
            std::future::pending().await
        }
    });
    let p = provider(t.clone());
    let r = request();
    let cancel = r.cancel.clone();
    let task = tokio::spawn(async move { collect(&p, r).await });
    ready.cancelled().await;
    cancel.cancel();
    assert_eq!(task.await.unwrap().unwrap_err(), Error::Cancelled);
    assert_eq!(t.count(), 1);
    assert!(t.requests.lock().unwrap()[0].cancel.is_cancelled());
}
#[tokio::test]
async fn late_credentials_after_cancellation_cannot_send_inference() {
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let ready = entered.clone();
    let held = release.clone();
    let t = Transport::new(|_| async { panic!("late credentials sent inference") });
    let p = DeepSeekProvider::with_transport(
        Arc::new(move |_| {
            let ready = ready.clone();
            let held = held.clone();
            Box::pin(async move {
                ready.cancel();
                held.cancelled().await;
                Ok("synthetic-test-key".into())
            })
        }),
        t.clone(),
        Duration::from_secs(2),
    )
    .unwrap();
    let r = request();
    let cancel = r.cancel.clone();
    let task = tokio::spawn(async move { collect(&p, r).await });
    entered.cancelled().await;
    cancel.cancel();
    release.cancel();
    assert_eq!(task.await.unwrap().unwrap_err(), Error::Cancelled);
    assert_eq!(t.count(), 0);
}
#[tokio::test]
async fn successful_http_still_requires_expected_body_and_type() {
    for kind in [None, Some("application/json"), Some("text/event-stream")] {
        let t = Transport::new(move |_| async move {
            let mut r = wire("");
            r.content_type = kind.map(str::to_owned);
            Ok(r)
        });
        let error = collect(&provider(t), request()).await.unwrap_err();
        match kind {
            Some("text/event-stream") => assert_eq!(error, Error::Provider(Failure::StreamEnded)),
            _ => assert!(error.to_string().contains("content type")),
        }
    }
}
#[tokio::test]
async fn shared_provider_isolates_concurrent_cancellation() {
    let dropped = Arc::new(AtomicBool::new(false));
    let observed = dropped.clone();
    let t = Transport::new(move |r| {
        let dropped = observed.clone();
        async move {
            let body: serde_json::Value = serde_json::from_str(&r.body.unwrap()).unwrap();
            Ok(if body["messages"][1]["content"] == "A" {
                response(
                    event(delta(json!({"content":"Partial A"}), None)),
                    4096,
                    true,
                    dropped,
                )
            } else {
                wire(complete("B completed"))
            })
        }
    });
    let p = Arc::new(provider(t.clone()));
    let a = support::conversation(p.clone(), vec![]);
    let b = support::conversation(p, vec![]);
    let first = a.submit("A".into()).unwrap();
    let second = b.submit("B".into()).unwrap();
    support::until(&a, |s| {
        s.messages.last().is_some_and(|m| m.text() == "Partial A")
    })
    .await;
    a.cancel(&first.operation_id);
    assert_eq!(
        support::complete(first).await.state,
        OperationState::Interrupted
    );
    assert_eq!(
        support::complete(second).await.state,
        OperationState::Completed
    );
    assert!(dropped.load(Ordering::SeqCst));
    assert_eq!(t.count(), 2);
}
#[tokio::test]
async fn model_discovery_only_bounded_neutral_metadata() {
    let t = Transport::new(|r| async move {
        assert_eq!(r.path, "models");
        assert!(r.body.is_none());
        Ok(json_response(
            json!({"object":"list","data":[{"id":"deepseek-flash","name":"DeepSeek Flash","context_window":1048576,"max_output_tokens":393216,"owned_by":"not exported","effort":{"supported_levels":["high"]}},{"id":"deepseek-v4-pro"}]}),
        ))
    });
    let models = provider(t.clone())
        .models(CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(
        serde_json::to_value(models).unwrap(),
        json!([{"id":"deepseek-flash","name":"DeepSeek Flash","contextWindow":1048576,"maxOutputTokens":393216,"efforts":[{"id":"none","name":"Off"},{"id":"high","name":"high"}]},{"id":"deepseek-v4-pro","name":"deepseek-v4-pro"}])
    );
    assert_eq!(t.count(), 1);
    let t = Transport::new(|_| async {
        Ok(json_response(
            json!({"object":"list","data":[{"id":"duplicate"},{"id":"duplicate"}]}),
        ))
    });
    assert_eq!(
        provider(t)
            .models(CancellationToken::new())
            .await
            .unwrap_err(),
        Error::Provider(Failure::Response)
    );
}
#[tokio::test]
async fn deepseek_shaped_responses_drive_approved_real_tools_and_durable_continuation() {
    let root = support::directory();
    let profile = root.path().join("profile");
    let calls = Arc::new(AtomicUsize::new(0));
    let count = calls.clone();
    let t = Transport::new(move |_| {
        let index = count.fetch_add(1, Ordering::SeqCst);
        async move {
            Ok(wire(if index == 0 {
                event(call(
                    &json!({"path":"result.txt","old_text":"","new_text":"approved content"})
                        .to_string(),
                    0,
                    "call-1",
                )) + &event(delta(json!({}), Some("tool_calls")))
                    + &event(json!("[DONE]"))
            } else {
                complete("File created")
            }))
        }
    });
    let p = Arc::new(provider(t.clone()));
    let tools = create_workspace_tools();
    let manager = AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
        (p.clone(), tools.clone())
    })
    .await
    .unwrap();
    let mut config = support::options(p.clone(), tools.clone());
    config.workspace = root.path().to_string_lossy().into();
    config.model = "deepseek-flash".into();
    let c = manager.create(config).await.unwrap();
    let run = c.submit("Create result.txt".into()).unwrap();
    let a = support::approval(&c).await;
    assert!(!root.path().join("result.txt").exists());
    assert_eq!(t.count(), 1);
    c.resolve_approval(&run.operation_id, &a.id, true);
    assert_eq!(
        support::complete(run).await.state,
        OperationState::Completed
    );
    assert_eq!(
        std::fs::read_to_string(root.path().join("result.txt")).unwrap(),
        "approved content"
    );
    assert_eq!(t.count(), 2);
    {
        let requests = t.requests.lock().unwrap();
        let body: serde_json::Value =
            serde_json::from_str(requests[1].body.as_ref().unwrap()).unwrap();
        assert_eq!(body["messages"][0]["role"], "system");
        assert_eq!(body["messages"][2]["role"], "assistant");
        assert_eq!(body["messages"][3]["tool_call_id"], "call-1");
        assert!(
            body["messages"][3]["content"]
                .as_str()
                .unwrap()
                .contains("Edited")
        );
    }
    manager.close().await.unwrap();
    let disk = std::fs::read_to_string(profile.join(format!("{}.json", c.id))).unwrap();
    assert!(!disk.contains("synthetic-test-key") && !disk.contains("Authorization"));
    let restored = AgentManager::open(JsonConversationStore::open(profile).await.unwrap(), |_| {
        (p.clone(), tools.clone())
    })
    .await
    .unwrap();
    assert_eq!(t.count(), 2);
    support::complete(
        restored
            .get(&c.id)
            .unwrap()
            .submit("Continue".into())
            .unwrap(),
    )
    .await;
    assert_eq!(t.count(), 3);
    let count = serde_json::from_str::<serde_json::Value>(
        t.requests.lock().unwrap()[2].body.as_ref().unwrap(),
    )
    .unwrap()["messages"]
        .as_array()
        .unwrap()
        .len();
    // Schemas are the availability authority, not extra system messages.
    assert_eq!(count, 6);
    restored.close().await.unwrap();
}
#[tokio::test]
async fn tool_failure_outcomes_explicit_in_deepseek_wire_context() {
    let mut r = request();
    r.messages = vec![
        ContextMessage::User {
            text: "Change".into(),
        },
        ContextMessage::Assistant {
            text: "".into(),
            calls: vec![ToolCall {
                id: "a".into(),
                name: "edit_file".into(),
                arguments: json!({"path":"x"}).as_object().unwrap().clone(),
            }],
        },
        ContextMessage::Tool {
            call_id: "a".into(),
            text: "May have had effects".into(),
            outcome: ToolOutcome::Interrupted,
        },
        ContextMessage::User {
            text: "Inspect instead".into(),
        },
    ];
    let body: serde_json::Value =
        serde_json::from_str(&exec_agent::providers::deepseek::request_body(&r).unwrap()).unwrap();
    assert_eq!(
        body["messages"][1]["tool_calls"][0]["function"]["arguments"],
        "{\"path\":\"x\"}"
    );
    let text = body["messages"][2]["content"].as_str().unwrap();
    assert!(text.contains("Tool outcome: interrupted") && text.contains("May have had effects"));
}
