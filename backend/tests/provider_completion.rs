//! Explicit non-final completions are next decisions, never retries or resumed tasks.
mod support;
use exec_agent::{Error, core::*};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use support::*;
use tokio_util::sync::CancellationToken;

fn progress() -> Script {
    response(vec![
        ProviderEvent::Text("Progress".into()),
        ProviderEvent::ResponseGap,
        ProviderEvent::Continue,
    ])
}

#[tokio::test]
async fn nonfinal_responses_exhaust_the_existing_budget_and_never_resume_on_restore() {
    let provider = FakeProvider::new(vec![progress(), progress()]);
    let mut opts = options(provider.clone(), vec![]);
    opts.max_steps = 2;
    let conversation = Conversation::new(opts, None).unwrap();
    let operation = complete(conversation.submit("Task".into()).unwrap()).await;
    assert_eq!(operation.state, OperationState::Failed);
    assert!(operation.error.unwrap().contains("step limit"));
    assert_eq!(provider.count(), 2);
    let saved = conversation.record();
    saved.validate().unwrap();
    let restored_provider = FakeProvider::new(vec![]);
    let restored =
        Conversation::new(options(restored_provider.clone(), vec![]), Some(saved)).unwrap();
    assert!(!restored.busy());
    assert_eq!(restored_provider.count(), 0);
}

#[tokio::test]
async fn cancellation_after_nonfinal_checkpoint_sends_no_next_request() {
    let provider = FakeProvider::new(vec![progress()]);
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let ready = entered.clone();
    let held = release.clone();
    let armed = Arc::new(AtomicBool::new(true));
    let mut opts = options(provider.clone(), vec![]);
    opts.checkpoint = Some(checkpoint(move |record| {
        let ready = ready.clone();
        let held = held.clone();
        let block = matches!(
            record.messages.last(),
            Some(Message::Assistant {
                status: MessageStatus::Completed,
                ..
            })
        ) && armed.swap(false, Ordering::SeqCst);
        async move {
            record.validate().unwrap();
            if block {
                ready.cancel();
                held.cancelled().await;
            }
            Ok(())
        }
    }));
    let conversation = Conversation::new(opts, None).unwrap();
    let run = conversation.submit("Task".into()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    assert!(!conversation.snapshot().response_gap); // Cleared with the completed response.
    assert!(conversation.cancel(&run.operation_id));
    release.cancel();
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(provider.count(), 1);
    conversation.record().validate().unwrap();
}

#[tokio::test]
async fn failed_stream_after_progress_never_executes_partial_tools_or_retries() {
    let provider = FakeProvider::new(vec![
        progress(),
        script(|_| {
            Box::pin(futures_util::stream::iter([
                Ok(call("partial")),
                Err(Error::Internal),
            ]))
        }),
    ]);
    let conversation = conversation(
        provider.clone(),
        vec![tool(None, |_| async {
            panic!("unfinalized tool executed")
        })],
    );
    assert_eq!(
        complete(conversation.submit("Task".into()).unwrap())
            .await
            .state,
        OperationState::Failed
    );
    assert_eq!(provider.count(), 2);
    assert!(outcomes(&conversation).is_empty());
    assert_eq!(conversation.snapshot().messages.len(), 2);
    assert_eq!(conversation.snapshot().messages[1].text(), "Progress");
    conversation.record().validate().unwrap();
}

#[tokio::test]
async fn unfinished_stream_preserves_partial_text_but_not_staged_calls_or_metadata() {
    let provider = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::Text("Partial".into()),
            call("partial"),
            ProviderEvent::Metadata {
                state: Some(serde_json::json!({"partial": true})),
                usage: None,
            },
        ]),
        answer(),
    ]);
    let chat = conversation(
        provider.clone(),
        vec![tool(None, |_| async { panic!("unfinished tool executed") })],
    );
    let operation = complete(chat.submit("Task".into()).unwrap()).await;
    assert_eq!(operation.state, OperationState::Failed);
    assert_eq!(provider.count(), 1);
    assert!(outcomes(&chat).is_empty());
    let record = chat.record();
    record.validate().unwrap();
    assert!(
        matches!(&record.messages[1], Message::Assistant { text, status: MessageStatus::Failed, calls, .. } if text == "Partial" && calls.is_empty())
    );
    assert!(record.provider_state.is_none());
    let restored = Conversation::new(options(provider.clone(), vec![]), Some(record)).unwrap();
    complete(restored.submit("Continue explicitly".into()).unwrap()).await;
    let requests = provider.requests.lock().unwrap();
    assert_eq!(requests.len(), 2);
    assert!(
        matches!(&requests[1].messages[1], ContextMessage::Assistant { text, calls } if text.ends_with("Partial") && calls.is_empty())
    );
    assert!(
        requests[1]
            .incomplete_message_ids
            .contains(&requests[1].message_ids[1])
    );
    assert!(requests[1].provider_state.is_none());
}

#[tokio::test]
async fn argument_activity_ends_on_visible_text_or_cancellation_without_publishing_a_call() {
    let (send, mut receive) = tokio::sync::mpsc::unbounded_channel();
    let provider = FakeProvider::new(vec![script(move |r| {
        Box::pin(async_stream::try_stream! {
            loop {
                tokio::select! {
                    _ = r.cancel.cancelled() => break,
                    event = receive.recv() => match event { Some(event) => yield event, None => break },
                }
            }
        })
    })]);
    let chat = conversation(provider, vec![]);
    let run = chat.submit("Illustrate".into()).unwrap();
    send.send(ProviderEvent::Text("Atlantis".into())).unwrap();
    let prose = until(&chat, |s| {
        s.messages.last().is_some_and(|m| m.text() == "Atlantis")
    })
    .await;
    assert!(!prose.generating_tool_arguments);
    send.send(ProviderEvent::ToolArgumentActivity).unwrap();
    let drafting = until(&chat, |s| s.generating_tool_arguments).await;
    assert!(drafting.active_tool_call_id.is_none() && drafting.resources.is_empty());
    send.send(ProviderEvent::Text(" was an island.".into()))
        .unwrap();
    let resumed = until(&chat, |s| {
        s.messages
            .last()
            .is_some_and(|m| m.text().ends_with("island."))
    })
    .await;
    assert!(!resumed.generating_tool_arguments);
    send.send(ProviderEvent::ToolArgumentActivity).unwrap();
    until(&chat, |s| s.generating_tool_arguments).await;
    assert!(chat.cancel(&run.operation_id));
    let stopped = chat.snapshot();
    assert!(!stopped.generating_tool_arguments);
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert!(outcomes(&chat).is_empty());
}
