mod support;

use exec_agent::{Error, core::*, manager::AgentManager, storage::JsonConversationStore};
use std::{fs, sync::Arc};
use support::*;
use tokio_util::sync::CancellationToken;

#[tokio::test]
async fn workspace_changes_reload_guides_and_preserve_history_across_restart() {
    let profile = directory();
    let old = directory();
    let new = directory();
    fs::write(old.path().join("AGENTS.md"), b"invalid\0instructions").unwrap();
    fs::write(new.path().join("AGENTS.md"), "before selection").unwrap();
    let provider = FakeProvider::new(vec![answer()]);
    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![]),
    )
    .await
    .unwrap();
    let mut library = manager.library_configuration().unwrap();
    library.automatic_titles = false;
    manager.update_library(library).await.unwrap();
    let c = manager
        .create_session(
            provider.clone(),
            vec![],
            Some("fake".into()),
            old.path().to_string_lossy().into_owned(),
            None,
            Some(vec![]),
        )
        .await
        .unwrap();
    let id = c.id.clone();
    assert!(manager.submit(&id, "not accepted".into()).await.is_err());
    assert!(!c.snapshot().configuration.instructions_frozen);
    assert!(c.snapshot().can_change_workspace);
    let changed = manager
        .select_workspace(&id, new.path().join(".").to_string_lossy().into_owned())
        .await
        .unwrap();
    let canonical = fs::canonicalize(new.path())
        .unwrap()
        .to_string_lossy()
        .into_owned();
    assert_eq!(changed.id, id);
    assert_eq!(changed.workspace, canonical);
    assert!(!changed.configuration.instructions_frozen);
    assert_eq!(
        changed.configuration.workspace_instructions.as_deref(),
        Some("before selection")
    );
    assert_eq!(provider.count(), 0);
    manager.close().await.unwrap();

    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![]),
    )
    .await
    .unwrap();
    let c = manager.get(&id).unwrap();
    assert_eq!(c.snapshot(), changed);
    assert!(matches!(
        manager
            .select_workspace(&id, old.path().to_string_lossy().into_owned())
            .await,
        Err(Error::Invalid(_))
    ));
    assert_eq!(c.snapshot(), changed);
    fs::write(new.path().join("AGENTS.md"), "loaded at acceptance").unwrap();
    complete(manager.submit(&id, "first".into()).await.unwrap()).await;
    let snapshot = manager.get(&id).unwrap().snapshot();
    assert_eq!(
        snapshot.configuration.workspace_instructions.as_deref(),
        Some("loaded at acceptance")
    );
    fs::write(old.path().join("AGENTS.md"), "replacement guide").unwrap();
    let changed = manager
        .select_workspace(&id, old.path().to_string_lossy().into_owned())
        .await
        .unwrap();
    assert_eq!(changed.messages, snapshot.messages);
    assert_eq!(changed.operation, snapshot.operation);
    assert_eq!(
        changed.configuration.workspace_instructions.as_deref(),
        Some("replacement guide")
    );
    let fork = manager.fork(&id, provider.clone(), vec![]).await.unwrap();
    fs::remove_file(new.path().join("AGENTS.md")).unwrap();
    let switched = manager.select_workspace(&fork.id, canonical).await.unwrap();
    assert_eq!(switched.configuration.workspace_instructions, None);
    assert_eq!(switched.messages, changed.messages);
    manager.close().await.unwrap();

    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![]),
    )
    .await
    .unwrap();
    assert_eq!(manager.get(&id).unwrap().snapshot(), changed);
    assert_eq!(manager.get(&fork.id).unwrap().snapshot(), switched);
    manager.close().await.unwrap();
}

#[tokio::test]
async fn workspace_write_blocks_submission_and_finishes_after_caller_detaches() {
    let old = directory();
    let new = directory();
    let new_path = fs::canonicalize(new.path())
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let ready = entered.clone();
    let held = release.clone();
    let expected = new_path.clone();
    let provider = FakeProvider::new(vec![answer()]);
    let mut options = ConversationOptions::new(provider, "fake", old.path().to_string_lossy());
    options.checkpoint = Some(checkpoint(move |record| {
        let ready = ready.clone();
        let held = held.clone();
        let wait = record.workspace == expected && record.messages.is_empty();
        async move {
            if wait {
                ready.cancel();
                held.cancelled().await;
            }
            Ok(())
        }
    }));
    let manager = Arc::new(AgentManager::default());
    let c = manager.create(options).await.unwrap();
    let id = c.id.clone();
    let updating = manager.clone();
    let target = new_path.clone();
    let task = tokio::spawn(async move { updating.select_workspace(&id, target).await });
    entered.cancelled().await;
    assert_ne!(c.snapshot().workspace, new_path);
    assert!(!c.snapshot().can_change_workspace);
    assert!(matches!(
        manager.submit(&c.id, "busy".into()).await,
        Err(Error::Busy)
    ));
    // A second picker choice queues behind the detached save instead of being lost.
    let next = manager.select_workspace(&c.id, old.path().to_string_lossy().into_owned());
    tokio::pin!(next);
    assert!(futures_util::poll!(&mut next).is_pending());
    task.abort();
    release.cancel();
    assert_eq!(
        next.await.unwrap().workspace,
        old.path().canonicalize().unwrap().to_string_lossy()
    );
    assert!(!c.snapshot().configuration.instructions_frozen);
    assert!(c.snapshot().can_change_workspace);
    // Use embedded submission so this fixture does not invoke automatic titles.
    complete(c.submit("ready".into()).unwrap()).await;
    assert!(c.snapshot().can_change_workspace);
    manager.close().await.unwrap();
}

#[tokio::test]
async fn failed_workspace_save_keeps_published_folder_and_never_retries() {
    let old = directory();
    let new = directory();
    let expected = fs::canonicalize(new.path())
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let mut options = ConversationOptions::new(
        FakeProvider::new(vec![]),
        "fake",
        old.path().to_string_lossy(),
    );
    options.checkpoint = Some(checkpoint(move |record| {
        let fail = record.workspace == expected;
        async move { if fail { Err(Error::Storage) } else { Ok(()) } }
    }));
    let manager = AgentManager::default();
    let c = manager.create(options).await.unwrap();
    let initial = c.snapshot().workspace;
    assert_eq!(
        manager
            .select_workspace(&c.id, new.path().to_string_lossy().into_owned())
            .await
            .unwrap_err(),
        Error::Storage
    );
    assert_eq!(c.snapshot().workspace, initial);
    assert!(c.snapshot().storage_error.is_some());
    assert!(!c.snapshot().can_change_workspace);
    assert_eq!(
        manager.select_workspace(&c.id, initial).await.unwrap_err(),
        Error::Storage
    );
    assert!(matches!(
        manager.submit(&c.id, "blocked".into()).await,
        Err(Error::Storage)
    ));
    manager.close().await.unwrap();
}

#[tokio::test]
async fn workspace_switch_lets_running_tool_finish_but_skips_rest_of_batch() {
    let manager = AgentManager::default();
    let old = directory();
    let new = directory();
    fs::write(new.path().join("AGENTS.md"), "new guide").unwrap();
    let provider = FakeProvider::new(vec![
        response(vec![call("running"), call("queued"), ProviderEvent::Done]),
        response(vec![call("fresh"), ProviderEvent::Done]),
        answer(),
    ]);
    let release = CancellationToken::new();
    let held = release.clone();
    let action = tool(None, move |context| {
        let held = held.clone();
        async move {
            held.cancelled().await;
            assert!(!context.cancel.is_cancelled());
            Ok(context.workspace)
        }
    });
    let mut opts = options(provider.clone(), vec![action]);
    opts.workspace = old.path().to_string_lossy().into_owned();
    let c = manager.create(opts).await.unwrap();
    let run = c
        .submit_with_instructions("act".into(), Some("old guide".into()))
        .unwrap();
    let before = until(&c, |s| s.active_tool_call_id.as_deref() == Some("running")).await;
    let changed = manager
        .select_workspace(&c.id, new.path().to_string_lossy().into_owned())
        .await
        .unwrap();
    assert_eq!(changed.active_tool_call_id, before.active_tool_call_id);
    release.cancel();
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(
        outcomes(&c),
        [
            ToolOutcome::Completed,
            ToolOutcome::NotExecuted,
            ToolOutcome::Completed
        ]
    );
    let snapshot = c.snapshot();
    assert_eq!(snapshot.messages[2].text(), before.workspace);
    assert_eq!(snapshot.messages[5].text(), changed.workspace);
    {
        let requests = provider.requests.lock().unwrap();
        assert!(requests[0].instructions.contains("old guide"));
        assert!(requests[1].instructions.contains(&changed.workspace));
        assert!(requests[1].instructions.contains("new guide"));
        assert!(!requests[1].instructions.contains("old guide"));
    }
    manager.close().await.unwrap();
}

#[tokio::test]
async fn workspace_switch_during_stream_does_not_retarget_late_calls() {
    let manager = AgentManager::default();
    let release = CancellationToken::new();
    let held = release.clone();
    let provider = FakeProvider::new(vec![
        script(move |_| {
            Box::pin(async_stream::try_stream! {
                yield ProviderEvent::Text("working".into());
                held.cancelled().await;
                yield call("late");
                yield ProviderEvent::Done;
            })
        }),
        answer(),
    ]);
    let action = tool(None, |context| async move { Ok(context.workspace) });
    let c = manager
        .create(options(provider.clone(), vec![action]))
        .await
        .unwrap();
    let run = c.submit("act".into()).unwrap();
    until(&c, |s| {
        s.messages.last().map(Message::text) == Some("working")
    })
    .await;
    let target = directory();
    let changed = manager
        .select_workspace(&c.id, target.path().to_string_lossy().into_owned())
        .await
        .unwrap();
    release.cancel();
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(outcomes(&c), [ToolOutcome::NotExecuted]);
    assert!(
        provider.requests.lock().unwrap()[1]
            .instructions
            .contains(&changed.workspace)
    );
    manager.close().await.unwrap();
}
