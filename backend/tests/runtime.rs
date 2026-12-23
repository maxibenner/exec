mod support;
use exec_agent::{
    Error, ProviderFailure, core::*, manager::AgentManager, storage::JsonConversationStore,
};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use support::*;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn streams_text_retains_context_and_isolates_snapshots_and_observers() {
    let provider = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::Text("Hello ".into()),
            ProviderEvent::Text("world".into()),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let c = conversation(provider.clone(), vec![]);
    let (_, mut events) = c.subscribe();
    let (_, disconnected) = c.subscribe();
    drop(disconnected);
    let run = c.submit("Hi".into()).unwrap();
    assert!(c.submit("Busy".into()).is_err());
    let id = run.operation_id.clone();
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert!(!c.cancel(&id));
    let deltas: Vec<_> = event_kinds(&mut events)
        .into_iter()
        .filter_map(|e| {
            if let EventKind::Text { delta, .. } = e {
                Some(delta)
            } else {
                None
            }
        })
        .collect();
    assert_eq!(deltas, ["Hello ", "world"]);
    c.snapshot().messages.clear();
    assert_eq!(c.snapshot().messages.len(), 2);
    complete(c.submit("Next prompt".into()).unwrap()).await;
    assert_eq!(
        provider.requests.lock().unwrap()[1].messages,
        vec![
            ContextMessage::User { text: "Hi".into() },
            ContextMessage::Assistant {
                text: "Hello world".into(),
                calls: vec![]
            },
            ContextMessage::User {
                text: "Next prompt".into()
            }
        ]
    );
}
#[tokio::test]
async fn approval_authorizes_only_exact_pending_operation_once() {
    let executions = Arc::new(AtomicUsize::new(0));
    let counter = executions.clone();
    let provider = FakeProvider::new(vec![
        response(vec![call("a"), ProviderEvent::Done]),
        answer(),
    ]);
    let c = conversation(
        provider.clone(),
        vec![tool(Some("Apply exact action"), move |_| {
            counter.fetch_add(1, Ordering::SeqCst);
            async { Ok("changed".into()) }
        })],
    );
    let run = c.submit("Change".into()).unwrap();
    let a = approval(&c).await;
    assert_eq!(executions.load(Ordering::SeqCst), 0);
    assert!(!c.resolve_approval("stale", &a.id, true));
    assert!(!c.resolve_approval(&run.operation_id, "stale", true));
    assert!(c.resolve_approval(&run.operation_id, &a.id, true));
    assert!(!c.resolve_approval(&run.operation_id, &a.id, true));
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(executions.load(Ordering::SeqCst), 1);
    assert_eq!(
        provider.requests.lock().unwrap()[1].messages.last(),
        Some(&ContextMessage::Tool {
            call_id: "a".into(),
            text: "changed".into(),
            outcome: ToolOutcome::Completed
        })
    );
}
#[tokio::test]
async fn denial_produces_tool_result_without_execution() {
    let p = FakeProvider::new(vec![
        response(vec![call("a"), ProviderEvent::Done]),
        answer(),
    ]);
    let c = conversation(
        p,
        vec![tool(Some("approve"), |_| async {
            panic!("denied action executed")
        })],
    );
    let run = c.submit("Change".into()).unwrap();
    let a = approval(&c).await;
    c.resolve_approval(&run.operation_id, &a.id, false);
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(outcomes(&c), [ToolOutcome::Denied]);
}
#[tokio::test]
async fn cancellation_withdraws_approval_pairs_all_calls_and_retains_context() {
    let p = FakeProvider::new(vec![
        response(vec![call("a"), call("b"), ProviderEvent::Done]),
        answer(),
    ]);
    let c = conversation(
        p.clone(),
        vec![tool(Some("approve"), |_| async {
            panic!("cancelled action executed")
        })],
    );
    let run = c.submit("Change".into()).unwrap();
    let a = approval(&c).await;
    let old = run.operation_id.clone();
    assert!(c.cancel(&old));
    assert!(!c.resolve_approval(&old, &a.id, true));
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(p.count(), 1);
    assert!(c.snapshot().approval.is_none());
    assert_eq!(
        outcomes(&c),
        [ToolOutcome::NotExecuted, ToolOutcome::NotExecuted]
    );
    let next = c.submit("Other work".into()).unwrap();
    assert!(!c.cancel(&old));
    complete(next).await;
    assert_eq!(
        p.requests.lock().unwrap()[1]
            .messages
            .iter()
            .filter(|m| matches!(m, ContextMessage::Tool { .. }))
            .count(),
        2
    );
}
#[tokio::test]
async fn cancelled_streaming_remains_in_context_as_an_incomplete_attempt() {
    let entered = CancellationToken::new();
    let signal = entered.clone();
    let p = FakeProvider::new(vec![
        script(move |r| {
            Box::pin(
                async_stream::try_stream! {yield ProviderEvent::Text("Partial".into());signal.cancel();r.cancel.cancelled().await;Err(Error::Cancelled)?;},
            )
        }),
        answer(),
    ]);
    let c = conversation(p.clone(), vec![]);
    let run = c.submit("First".into()).unwrap();
    entered.cancelled().await;
    c.cancel(&run.operation_id);
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert!(
        matches!(&c.snapshot().messages[1],Message::Assistant{text,status:MessageStatus::Interrupted,..} if text=="Partial")
    );
    complete(c.submit("Next".into()).unwrap()).await;
    let requests = p.requests.lock().unwrap();
    assert!(matches!(
        &requests[1].messages[1],
        ContextMessage::Assistant { text, calls }
        if text.contains("was interrupted before completion")
            && text.ends_with("Partial") && calls.is_empty()
    ));
    assert_eq!(requests[1].messages.len(), requests[1].message_ids.len());
    assert_eq!(requests[1].message_ids[1], c.snapshot().messages[1].id());
}
#[tokio::test]
async fn duplicate_call_ids_fail_without_execution_or_resend() {
    let p = FakeProvider::new(vec![response(vec![
        call("a"),
        call("a"),
        ProviderEvent::Done,
    ])]);
    let c = conversation(
        p.clone(),
        vec![tool(None, |_| async { panic!("duplicate call executed") })],
    );
    let operation = complete(c.submit("Change".into()).unwrap()).await;
    assert_eq!(operation.state, OperationState::Failed);
    assert_eq!(
        operation.error,
        Some(Error::Provider(ProviderFailure::MalformedResponse).to_string())
    );
    assert_eq!(p.count(), 1);
    assert!(outcomes(&c).is_empty());
    c.record().validate().unwrap();
}
#[tokio::test]
async fn running_tool_cancellation_waits_for_cleanup_and_preserves_successful_result() {
    let release = CancellationToken::new();
    let held = release.clone();
    let p = FakeProvider::new(vec![response(vec![
        call("a"),
        call("b"),
        ProviderEvent::Done,
    ])]);
    let c = conversation(
        p.clone(),
        vec![tool(None, move |_| {
            let held = held.clone();
            async move {
                held.cancelled().await;
                Ok("Possibly changed".into())
            }
        })],
    );
    let run = c.submit("Change".into()).unwrap();
    until(&c, |s| s.active_tool_call_id.is_some()).await;
    c.cancel(&run.operation_id);
    assert!(c.busy());
    assert!(c.submit("Overlap".into()).is_err());
    release.cancel();
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(p.count(), 1);
    assert_eq!(
        outcomes(&c),
        [ToolOutcome::Completed, ToolOutcome::NotExecuted]
    );
    assert_eq!(c.snapshot().messages[2].text(), "Possibly changed");
}
#[tokio::test]
async fn rejection_is_not_resent_or_turned_into_an_assistant_message() {
    let error = Error::Provider(ProviderFailure::FailedResponse);
    let failure = error.clone();
    let p = FakeProvider::new(vec![
        script(move |_| Box::pin(futures_util::stream::once(async move { Err(failure) }))),
        answer(),
    ]);
    let c = conversation(p.clone(), vec![]);
    let op = complete(c.submit("Hi".into()).unwrap()).await;
    assert_eq!(op.state, OperationState::Failed);
    assert_eq!(op.error, Some(error.to_string()));
    assert!(matches!(
        c.snapshot().messages.as_slice(),
        [Message::User { .. }]
    ));
    assert_eq!(p.count(), 1);
    let restored = Conversation::new(options(p.clone(), vec![]), Some(c.record())).unwrap();
    complete(restored.submit("Next request".into()).unwrap()).await;
    let requests = p.requests.lock().unwrap();
    assert!(matches!(
        requests[1].messages.as_slice(),
        [ContextMessage::User { .. }, ContextMessage::User { .. }]
    ));
    assert!(requests[1].incomplete_message_ids.is_empty());
}

#[tokio::test]
async fn default_turn_continues_past_128_decisions_to_an_answer() {
    let mut scripts = (0..129)
        .map(|i| response(vec![call(&format!("call-{i}")), ProviderEvent::Done]))
        .collect::<Vec<_>>();
    scripts.push(answer());
    let p = FakeProvider::new(scripts);
    let c = conversation(p.clone(), vec![tool(None, |_| async { Ok("done".into()) })]);
    let op = complete(c.submit("Run tools".into()).unwrap()).await;
    assert_eq!(p.count(), 130);
    assert_eq!(outcomes(&c), [ToolOutcome::Completed; 129]);
    assert_eq!(op.state, OperationState::Completed);
    c.record().validate().unwrap();
}

#[tokio::test]
async fn restored_budget_reserves_an_answer_after_the_result() {
    let profile = directory();
    let p = FakeProvider::new(vec![
        response(vec![call("a"), ProviderEvent::Done]),
        answer(),
    ]);
    let change = tool(None, |_| async { Ok("done".into()) });
    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (p.clone(), vec![change.clone()]),
    )
    .await
    .unwrap();
    let mut opts = options(p.clone(), vec![change.clone()]);
    opts.max_steps = 2;
    opts.workspace = profile.path().to_string_lossy().into_owned();
    let c = manager.create(opts).await.unwrap();
    manager.close().await.unwrap();
    let restored = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (p.clone(), vec![change.clone()]),
    )
    .await
    .unwrap();
    let chat = restored.get(&c.id).unwrap();
    assert_eq!(chat.record().max_steps, 2);
    let op = complete(chat.submit("Change".into()).unwrap()).await;
    assert_eq!(op.state, OperationState::Completed);
    assert_eq!(outcomes(&chat), [ToolOutcome::Completed]);
    {
        let requests = p.requests.lock().unwrap();
        assert_eq!(requests.len(), 2);
        assert!(requests[0].tools.iter().any(|tool| tool.name == "change"));
        assert!(requests[1].tools.is_empty());
        assert!(requests[1].instructions.contains("final answer"));
        assert!(
            matches!(requests[1].messages.last(), Some(ContextMessage::Tool {text, ..}) if text == "done")
        );
    }
    restored.close().await.unwrap();
}

#[tokio::test]
async fn one_decision_cannot_execute_an_action_even_if_the_provider_asks() {
    let p = FakeProvider::new(vec![response(vec![call("a"), ProviderEvent::Done])]);
    let mut opts = options(
        p.clone(),
        vec![tool(None, |_| async { panic!("final step ran a tool") })],
    );
    opts.max_steps = 1;
    let c = Conversation::new(opts, None).unwrap();
    let op = complete(c.submit("Change".into()).unwrap()).await;
    assert_eq!(op.state, OperationState::Failed);
    assert!(op.error.unwrap().contains("step limit"));
    assert_eq!(p.count(), 1);
    assert!(p.requests.lock().unwrap()[0].tools.is_empty());
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
    c.record().validate().unwrap();
}
#[tokio::test]
async fn cancellation_before_startup_sends_no_inference() {
    let p = FakeProvider::new(vec![]);
    let c = conversation(p.clone(), vec![]);
    let run = c.submit("Cancel".into()).unwrap();
    assert!(c.cancel(&run.operation_id));
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(p.count(), 0);
}
#[tokio::test]
async fn cancellation_after_approval_before_execution_prevents_effects() {
    let c = conversation(
        FakeProvider::new(vec![response(vec![call("a"), ProviderEvent::Done])]),
        vec![tool(Some("approve"), |_| async {
            panic!("cancelled action executed")
        })],
    );
    let run = c.submit("Change".into()).unwrap();
    let a = approval(&c).await;
    c.resolve_approval(&run.operation_id, &a.id, true);
    c.cancel(&run.operation_id);
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert!(c.snapshot().approval.is_none());
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
}
#[tokio::test]
async fn preparation_errors_reach_the_next_decision_without_execution() {
    let tool = Arc::new(TestTool {
        approval: None,
        fail_preparation: true,
        executor: Arc::new(|_| Box::pin(async { panic!("preparation failed") })),
    });
    let p = FakeProvider::new(vec![
        response(vec![call("a"), ProviderEvent::Done]),
        answer(),
    ]);
    let c = conversation(p.clone(), vec![tool]);
    assert_eq!(
        complete(c.submit("Change".into()).unwrap()).await.state,
        OperationState::Completed
    );
    assert_eq!(outcomes(&c), [ToolOutcome::Failed]);
    assert_eq!(c.snapshot().messages[2].text(), Error::Internal.to_string());
    assert!(matches!(
        p.requests.lock().unwrap()[1].messages.last(),
        Some(ContextMessage::Tool { call_id, text, outcome: ToolOutcome::Failed })
        if call_id == "a" && text == &Error::Internal.to_string()
    ));
}
#[tokio::test]
async fn tool_failures_keep_the_local_and_provider_causes() {
    let p = FakeProvider::new(vec![
        response(vec![call("a"), call("b"), ProviderEvent::Done]),
        answer(),
    ]);
    let c = conversation(
        p.clone(),
        vec![tool(None, |ctx| async move {
            Err(if ctx.call_id == "a" {
                Error::Invalid("Missing path: report.csv")
            } else {
                Error::Provider(ProviderFailure::RateLimit)
            })
        })],
    );
    let operation = complete(c.submit("Check".into()).unwrap()).await;
    assert_eq!(operation.state, OperationState::Completed);
    let requests = p.requests.lock().unwrap();
    assert!(matches!(requests[1].messages.as_slice(), [_, _,
        ContextMessage::Tool { text: a, outcome: ToolOutcome::Failed, .. },
        ContextMessage::Tool { text: b, outcome: ToolOutcome::Failed, .. }
    ] if a == "Missing path: report.csv" && b == &Error::Provider(ProviderFailure::RateLimit).to_string()));
}
#[tokio::test]
async fn manager_conversations_have_independent_cancellation_and_context() {
    let a_started = CancellationToken::new();
    let b_started = CancellationToken::new();
    let release = CancellationToken::new();
    let ready = b_started.clone();
    let held = release.clone();
    let a = FakeProvider::new(vec![waiting(a_started.clone())]);
    let b = FakeProvider::new(vec![script(move |_| {
        Box::pin(
            async_stream::try_stream! {ready.cancel();held.cancelled().await;yield ProviderEvent::Text("Independent".into());yield ProviderEvent::Done;},
        )
    })]);
    let manager = AgentManager::default();
    let first = manager.create(options(a.clone(), vec![])).await.unwrap();
    let second = manager.create(options(b.clone(), vec![])).await.unwrap();
    let run_a = first.submit("First".into()).unwrap();
    let run_b = second.submit("Second".into()).unwrap();
    a_started.cancelled().await;
    b_started.cancelled().await;
    assert_eq!(
        manager
            .list()
            .unwrap()
            .iter()
            .filter(|s| s.operation.as_ref().unwrap().state == OperationState::Running)
            .count(),
        2
    );
    manager.delete(&first.id).await.unwrap();
    assert_eq!(complete(run_a).await.state, OperationState::Interrupted);
    assert!(second.busy());
    release.cancel();
    assert_eq!(complete(run_b).await.state, OperationState::Completed);
    assert_eq!(
        b.requests.lock().unwrap()[0].messages,
        vec![ContextMessage::User {
            text: "Second".into()
        }]
    );
    assert_eq!(a.count(), 1);
    assert!(manager.get(&first.id).is_err());
    assert_eq!(manager.list().unwrap().len(), 1);
    manager.close().await.unwrap();
}
