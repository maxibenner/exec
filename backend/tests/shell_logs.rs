mod support;
use exec_agent::{core::*, manager::AgentManager, tools::create_shell_tool};
use serde_json::json;
use std::{
    fs,
    os::unix::fs::{FileExt, PermissionsExt},
    path::PathBuf,
};
use support::*;

fn shell(command: &str) -> Script {
    response(vec![
        ProviderEvent::ToolCall(ToolCall {
            id: new_id(),
            name: "shell".into(),
            arguments: json!({"command":command,"description":"Inspect generated output"})
                .as_object()
                .unwrap()
                .clone(),
        }),
        ProviderEvent::Done,
    ])
}

fn last_log(c: &Conversation) -> (String, PathBuf) {
    let text = c
        .snapshot()
        .messages
        .into_iter()
        .rev()
        .find_map(|m| match m {
            Message::Tool { text, .. } => Some(text),
            _ => None,
        })
        .unwrap();
    let relative = text
        .lines()
        .find_map(|line| line.strip_prefix("Log: $SESSION/"))
        .unwrap();
    let path = c.session_dir().join(relative);
    (text, path)
}

#[tokio::test]
async fn no_workspace_runs_in_session_and_retains_output_past_64_mib() {
    let provider = FakeProvider::new(vec![
        shell(
            r#"set -e
            test "$PWD" -ef "$SESSION"
            test -z "${WORKSPACE+x}"
            printf BEGIN
            head -c 67108864 /dev/zero
            printf 'END' >&2"#,
        ),
        answer(),
    ]);
    let manager = AgentManager::default();
    let sessions = directory();
    manager
        .attach_files(
            exec_agent::files::FileStore::open(sessions.path().join("files"))
                .await
                .unwrap(),
        )
        .unwrap();
    let mut config = ConversationOptions::new(provider.clone(), "fake", "");
    config.tools = vec![create_shell_tool()];
    let c = manager.create(config).await.unwrap();
    assert_eq!(
        complete(c.submit("run".into()).unwrap()).await.state,
        OperationState::Completed
    );
    assert_eq!(outcomes(&c), [ToolOutcome::Completed]);
    assert!(
        provider.requests.lock().unwrap()[0]
            .tools
            .iter()
            .any(|t| t.name == "shell")
    );
    assert!(c.snapshot().resources.is_empty());
    let (text, path) = last_log(&c);
    assert!(text.contains("BEGIN") && text.contains("Output truncated") && text.ends_with("END"));
    assert!(text.len() < 32768);
    let file = fs::File::open(&path).unwrap();
    assert_eq!(file.metadata().unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(file.metadata().unwrap().len(), 67108864 + 8);
    let mut tail = [0; 3];
    file.read_exact_at(&mut tail, 67108864 + 5).unwrap();
    assert_eq!(&tail, b"END");
    manager.delete(&c.id).await.unwrap();
    assert!(!path.exists());
}

#[tokio::test]
async fn fork_resolves_the_same_portable_log_path_to_its_own_copy() {
    let profile = directory();
    let provider = FakeProvider::new(vec![shell("printf original"), answer()]);
    let manager = AgentManager::open(
        exec_agent::storage::JsonConversationStore::open(profile.path())
            .await
            .unwrap(),
        |_| (provider.clone(), vec![create_shell_tool()]),
    )
    .await
    .unwrap();
    let sessions = directory();
    manager
        .attach_files(
            exec_agent::files::FileStore::open(sessions.path().join("files"))
                .await
                .unwrap(),
        )
        .unwrap();
    let mut config = ConversationOptions::new(provider.clone(), "fake", "");
    config.tools = vec![create_shell_tool()];
    let parent = manager.create(config).await.unwrap();
    assert_eq!(
        complete(parent.submit("run".into()).unwrap()).await.state,
        OperationState::Completed
    );
    let fork = manager
        .fork(&parent.id, provider, vec![create_shell_tool()])
        .await
        .unwrap();
    let (text, original) = last_log(&parent);
    let (copied_text, copied) = last_log(&fork);
    assert_eq!(text, copied_text);
    assert_ne!(original, copied);
    fs::write(&original, "changed").unwrap();
    manager.delete(&parent.id).await.unwrap();
    assert_eq!(fs::read(&copied).unwrap(), b"original");
    manager.delete(&fork.id).await.unwrap();
    assert!(!copied.exists());
    manager.close().await.unwrap();
}

#[tokio::test]
async fn denial_creates_no_log_and_stop_keeps_diagnostics_in_the_session() {
    let workspace = directory();
    let provider = FakeProvider::new(vec![
        shell("touch denied"),
        answer(),
        shell(
            r#"test "$PWD" -ef "$WORKSPACE" && printf started && touch "$SESSION/ready"; sleep 30"#,
        ),
    ]);
    let manager = AgentManager::default();
    let sessions = directory();
    manager
        .attach_files(
            exec_agent::files::FileStore::open(sessions.path().join("files"))
                .await
                .unwrap(),
        )
        .unwrap();
    let mut config = options(provider.clone(), vec![create_shell_tool()]);
    config.workspace = workspace.path().to_string_lossy().into_owned();
    let c = manager.create(config).await.unwrap();
    let denied = c.submit("deny".into()).unwrap();
    let pending = approval(&c).await;
    assert!(pending.description.contains("touch denied"));
    assert!(pending.description.contains("Timeout: none"));
    assert!(c.resolve_approval(&denied.operation_id, &pending.id, false));
    assert_eq!(complete(denied).await.state, OperationState::Completed);
    assert!(!workspace.path().join("denied").exists());
    assert!(!c.session_dir().join("logs").exists());

    let run = c.submit("stop".into()).unwrap();
    let pending = approval(&c).await;
    assert!(c.resolve_approval(&run.operation_id, &pending.id, true));
    wait_file(&c.session_dir().join("ready")).await;
    assert!(c.cancel(&run.operation_id));
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(
        outcomes(&c),
        [ToolOutcome::Denied, ToolOutcome::Interrupted]
    );
    let (text, path) = last_log(&c);
    assert!(text.contains("interrupted") && text.contains("started"));
    assert_eq!(fs::read(path).unwrap(), b"started");
    assert!(workspace.path().read_dir().unwrap().next().is_none());
    assert_eq!(provider.count(), 3);
    manager.delete(&c.id).await.unwrap();
}

#[tokio::test]
async fn fork_during_shell_copies_current_files_without_waiting_or_replaying() {
    let profile = directory();
    let provider = FakeProvider::new(vec![shell(
        r#"printf before > "$SESSION/result"; touch "$SESSION/ready"; sleep 30"#,
    )]);
    let manager = AgentManager::open(
        exec_agent::storage::JsonConversationStore::open(profile.path())
            .await
            .unwrap(),
        |_| (provider.clone(), vec![create_shell_tool()]),
    )
    .await
    .unwrap();
    let mut config = ConversationOptions::new(provider.clone(), "fake", "");
    config.tools = vec![create_shell_tool()];
    let parent = manager.create(config).await.unwrap();
    let run = parent.submit("run".into()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        while !parent.session_dir().join("ready").exists() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let fork = tokio::time::timeout(
        std::time::Duration::from_secs(3),
        manager.fork(&parent.id, provider.clone(), vec![create_shell_tool()]),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(parent.busy());
    assert!(!fork.busy());
    assert!(outcomes(&fork).is_empty());
    assert_eq!(provider.requests.lock().unwrap().len(), 1);
    fs::write(parent.session_dir().join("result"), "after").unwrap();
    assert_eq!(
        fs::read(fork.session_dir().join("result")).unwrap(),
        b"before"
    );
    parent.cancel(&run.operation_id);
    complete(run).await;
    manager.close().await.unwrap();
}
