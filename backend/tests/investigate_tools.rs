mod support;

use async_trait::async_trait;
use exec_agent::{Error, ProviderFailure, Result, core::*, tools::create_file_tools};
use serde_json::{Value, json};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use support::*;
use tokio_util::sync::CancellationToken;

fn invoke(name: &str, id: &str, args: Value) -> ProviderEvent {
    ProviderEvent::ToolCall(ToolCall {
        name: name.into(),
        id: id.into(),
        arguments: args.as_object().unwrap().clone(),
    })
}

struct Probe {
    name: &'static str,
    inner: Arc<dyn Tool>,
    revoked: CancellationToken,
    prepared: AtomicUsize,
}
impl Probe {
    fn new(name: &'static str, inner: Arc<dyn Tool>) -> Arc<Self> {
        Arc::new(Self {
            name,
            inner,
            revoked: CancellationToken::new(),
            prepared: AtomicUsize::new(0),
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
    fn available(&self, _: &ToolContext) -> bool {
        !self.revoked.is_cancelled()
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        self.prepared.fetch_add(1, Ordering::SeqCst);
        if context.call_id == "revoke-in-prepare" {
            self.revoked.cancel();
        }
        self.inner.prepare(args, context).await
    }
}

fn schemas(r: &ProviderRequest, expected: &[&str]) {
    assert_eq!(
        r.tools.iter().map(|d| d.name.as_str()).collect::<Vec<_>>(),
        expected
    );
    assert!(
        !r.messages
            .iter()
            .any(|message| matches!(message, ContextMessage::ToolAvailability { .. }))
    );
}

#[tokio::test]
async fn researches_with_parent_executors_and_private_continuation_state() {
    let root = directory();
    std::fs::write(root.path().join("evidence.txt"), "sample evidence").unwrap();
    let provider = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::Text("intermediate only".into()),
            invoke("list_files", "ls", json!({"path":"."})),
            invoke(
                "search_text",
                "search",
                json!({"path":".", "query":"sample"}),
            ),
            invoke(
                "read_file",
                "read",
                json!({"path":"evidence.txt", "start_line":1, "end_line":1}),
            ),
            invoke("web_search", "web", json!({})),
            invoke("fetch_content", "fetch", json!({})),
            ProviderEvent::Metadata {
                state: Some(json!({"opaque":"private"})),
                usage: None,
            },
            ProviderEvent::Continue,
        ]),
        answer(),
    ]);
    let mut tools = create_file_tools();
    for name in ["web_search", "fetch_content"] {
        tools.push(Probe::new(
            name,
            tool(None, |ctx| async move {
                assert_eq!(ctx.search_model.as_deref(), Some("search-route"));
                assert!(ctx.operation_id.is_empty() && ctx.capture_preview.is_none());
                Ok(format!("research via {}", ctx.call_id))
            }),
        ));
    }
    let mut opts = options(provider.clone(), tools);
    opts.workspace = root.path().to_str().unwrap().into();
    opts.settings.search_model = Some("search-route".into());
    opts.max_steps = 2;
    let c = Conversation::new(opts, None).unwrap();
    let before = c.record();
    assert_eq!(
        c.investigate("quote", "query", CancellationToken::new())
            .await
            .unwrap(),
        "Completed answer"
    );
    assert_eq!(c.record(), before);
    let requests = provider.requests.lock().unwrap();
    let [plan, followup] = requests.as_slice() else {
        panic!("expected one continuation")
    };
    schemas(
        plan,
        &[
            "fetch_content",
            "list_files",
            "read_file",
            "search_text",
            "web_search",
        ],
    );
    schemas(followup, &[]); // last step is answer-only
    assert!(
        followup.messages.starts_with(&plan.messages)
            && followup.message_ids.starts_with(&plan.message_ids)
    );
    assert_eq!(followup.message_ids.len(), followup.messages.len());
    assert_eq!(followup.provider_state, Some(json!({"opaque":"private"})));
    for (id, evidence) in [
        ("ls", "evidence.txt"),
        ("search", "sample evidence"),
        ("read", "sample evidence"),
        ("web", "research via web"),
        ("fetch", "research via fetch"),
    ] {
        assert!(followup.messages.iter().any(|m| matches!(m, ContextMessage::Tool {call_id, text, outcome: ToolOutcome::Completed} if call_id == id && text.contains(evidence))));
    }
}

#[tokio::test]
async fn research_continues_across_batches_without_a_default_decision_budget() {
    let mut scripts: Vec<_> = (0..9)
        .map(|i| {
            response(vec![
                invoke("read_file", &format!("read-{i}"), json!({})),
                ProviderEvent::Done,
            ])
        })
        .collect();
    scripts.push(answer());
    let p = FakeProvider::new(scripts);
    let read = Probe::new("read_file", tool(None, |_| async { Ok("evidence".into()) }));
    let c = conversation(p.clone(), vec![read.clone()]);
    assert_eq!(
        c.investigate("quote", "query", CancellationToken::new())
            .await
            .unwrap(),
        "Completed answer"
    );
    assert_eq!(read.prepared.load(Ordering::SeqCst), 9);
    assert!(c.record().messages.is_empty());
}

#[tokio::test]
async fn unsolicited_disabled_unavailable_or_nonresearch_call_rejects_batch_before_prepare() {
    let denied = [
        "shell",
        "edit_file",
        "generate_image",
        "create_illustration",
        "delegate",
        "wait",
        "show_file",
        "inspect_file",
        "take_screenshot",
        "future_tool",
        "read_file",
        "web_search",
        "search_text",
    ];
    let provider = FakeProvider::new(
        denied
            .iter()
            .map(|name| {
                response(vec![
                    invoke("fetch_content", "valid", json!({})),
                    invoke(name, "forged", json!({})),
                    ProviderEvent::Done,
                ])
            })
            .collect(),
    );
    let inner = tool(None, |_| async {
        panic!("no call in a rejected batch may execute")
    });
    let probes: Vec<_> = denied
        .iter()
        .copied()
        .chain(["fetch_content"])
        .filter(|&n| n != "search_text")
        .map(|n| Probe::new(n, inner.clone()))
        .collect();
    probes
        .iter()
        .find(|p| p.name == "web_search")
        .unwrap()
        .revoked
        .cancel();
    let mut opts = options(
        provider.clone(),
        probes.iter().map(|t| t.clone() as Arc<dyn Tool>).collect(),
    );
    opts.metadata.disabled_tools = vec!["read_file".into()];
    let c = Conversation::new(opts, None).unwrap();
    for name in denied {
        assert_eq!(
            c.investigate("a", "b", CancellationToken::new()).await,
            Err(Error::Provider(ProviderFailure::MalformedResponse)),
            "{name}"
        );
    }
    assert!(
        probes
            .iter()
            .all(|p| p.prepared.load(Ordering::SeqCst) == 0)
    );
    for r in provider.requests.lock().unwrap().iter() {
        schemas(r, &["fetch_content"]);
    }
}

#[tokio::test]
async fn rechecks_runtime_at_dispatch_and_never_uses_parent_consent() {
    let denied = tool(Some("requires consent"), |_| async {
        panic!("no approval or execution")
    });
    let unavailable = Probe::new("web_search", denied.clone());
    let revoke = unavailable.revoked.clone();
    let provider = FakeProvider::new(vec![
        script(move |r| {
            revoke.cancel();
            response(vec![
                invoke("web_search", "after-offer", json!({})),
                ProviderEvent::Done,
            ])(r)
        }),
        response(vec![
            invoke("read_file", "manual", json!({})),
            ProviderEvent::Done,
        ]),
        response(vec![
            invoke("read_file", "auto", json!({})),
            ProviderEvent::Done,
        ]),
        response(vec![
            invoke("list_files", "revoke-in-prepare", json!({})),
            ProviderEvent::Done,
        ]),
    ]);
    let read = Probe::new("read_file", denied);
    let list = Probe::new(
        "list_files",
        tool(None, |_| async { panic!("revoked during preparation") }),
    );
    let c = conversation(
        provider.clone(),
        vec![unavailable.clone(), read.clone(), list.clone()],
    );
    for n in 0..4 {
        if n == 2 {
            c.update_auto_approve(true).await.unwrap();
        }
        assert!(matches!(
            c.investigate("a", "b", CancellationToken::new()).await,
            Err(Error::Invalid(_))
        ));
        assert!(c.snapshot().approval.is_none());
    }
    assert_eq!(unavailable.prepared.load(Ordering::SeqCst), 0);
    assert_eq!(read.prepared.load(Ordering::SeqCst), 2);
    assert_eq!(list.prepared.load(Ordering::SeqCst), 1);
    schemas(
        &provider.requests.lock().unwrap()[0],
        &["list_files", "read_file", "web_search"],
    );
}

#[tokio::test]
async fn disabling_then_reenabling_cancels_inflight_executor_without_continuation() {
    let provider = FakeProvider::new(vec![response(vec![
        invoke("web_search", "active", json!({})),
        ProviderEvent::Done,
    ])]);
    let (started, mut token) = tokio::sync::mpsc::unbounded_channel();
    let probe = Probe::new(
        "web_search",
        tool(None, move |ctx| {
            started.send(ctx.cancel).unwrap();
            std::future::pending()
        }),
    );
    let c = conversation(provider.clone(), vec![probe]);
    let work = c.investigate("a", "b", CancellationToken::new());
    tokio::pin!(work);
    assert!(futures_util::poll!(&mut work).is_pending());
    let executor = token.try_recv().unwrap();
    c.update_disabled_tools(vec!["web_search".into()])
        .await
        .unwrap();
    c.update_disabled_tools(vec![]).await.unwrap();
    assert_eq!(work.await, Err(Error::Cancelled));
    assert!(executor.is_cancelled());
    assert_eq!(provider.count(), 1);
    assert!(c.record().messages.is_empty());
}
