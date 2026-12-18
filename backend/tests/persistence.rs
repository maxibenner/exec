mod support;
use exec_agent::{
    Error,
    core::*,
    manager::AgentManager,
    storage::{ConversationStore, JsonConversationStore},
};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};
use support::*;
use tokio_util::sync::CancellationToken;
fn empty_record() -> ConversationRecord {
    conversation(FakeProvider::new(vec![]), vec![]).record()
}
#[tokio::test]
async fn large_transcripts_reopen_and_trailing_garbage_is_isolated() {
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let mut record = empty_record();
    record.configuration.as_mut().unwrap().instructions_frozen = true;
    record.operation = Some(Operation {
        id: new_id(),
        state: OperationState::Completed,
        kind: None,
        error: None,
    });
    for _ in 0..144 {
        record.messages.push(Message::User {
            id: new_id(),
            text: "a".repeat(120 * 1024),
            images: vec![],
            files: vec![],
            audio_account: None,
            audio: vec![],
            paste_ranges: vec![],
        });
    }
    let path = root.path().join(format!("{}.json", record.id));
    store.save(record.clone()).await.unwrap();
    assert!(fs::metadata(path).unwrap().len() > 16 * 1024 * 1024);
    let corrupt = empty_record();
    let mut bytes = serde_json::to_vec(&corrupt).unwrap();
    bytes.resize(bytes.len() + 64 * 1024, 0);
    fs::write(root.path().join(format!("{}.json", corrupt.id)), bytes).unwrap();
    store.close().await.unwrap();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let catalog = store.load_catalog().await.unwrap();
    assert!(catalog.records == vec![record]);
    assert_eq!(catalog.unreadable, vec![corrupt.id]);
    store.close().await.unwrap();
}

#[tokio::test]
#[ignore = "writes and parses over 500 MB of JSON"]
async fn restore_accepts_json_larger_than_the_former_session_limit() {
    use std::io::{self, Read};
    let root = directory();
    let record = empty_record();
    let mut file = fs::File::create(root.path().join(format!("{}.json", record.id))).unwrap();
    serde_json::to_writer(&mut file, &record).unwrap();
    // Valid trailing whitespace exercises the file size without a huge in-memory fixture.
    io::copy(&mut io::repeat(b' ').take(500_000_000), &mut file).unwrap();
    drop(file);
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    assert!(store.load().await.unwrap() == vec![record]);
    store.close().await.unwrap();
}

#[tokio::test]
async fn image_bytes_are_limited_per_message_not_across_the_transcript() {
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let mut record = empty_record();
    record.configuration.as_mut().unwrap().instructions_frozen = true;
    record.operation = Some(Operation {
        id: new_id(),
        state: OperationState::Completed,
        kind: None,
        error: None,
    });
    // 60 distinct references at 8 MiB each exceed the former 500 MB budget.
    for _ in 0..60 {
        let image = ImageRef {
            id: new_id(),
            name: "test.png".into(),
            media_type: "image/png".into(),
            width: 1,
            height: 1,
            byte_count: 8 * 1024 * 1024,
            sha256: "a".repeat(64),
        };
        record.resources.push(ResourceRef {
            id: image.id.clone(),
            call_id: String::new(),
            kind: ResourceKind::Image,
        });
        record.messages.push(Message::User {
            id: new_id(),
            text: "image".into(),
            images: vec![image],
            files: vec![],
            audio_account: None,
            audio: vec![],
            paste_ranges: vec![],
        });
    }
    store.save(record.clone()).await.unwrap();
    let mut invalid = record.clone();
    let Message::User { images, .. } = &mut invalid.messages[0] else {
        unreachable!()
    };
    for message in &record.messages[1..5] {
        images.extend_from_slice(message.images());
    }
    assert!(store.save(invalid).await.is_err());
    assert!(store.load().await.unwrap() == vec![record]);
    store.close().await.unwrap();
}

#[tokio::test]
async fn large_replacements_are_canonical_atomic_snapshots_across_restart() {
    use std::io::Read;
    // Honor TMPDIR so the same test can exercise a non-cloning volume.
    let scratch = tempfile::tempdir().unwrap();
    let root = scratch.path().join("profile");
    let store = JsonConversationStore::open(&root).await.unwrap();
    let mut record = empty_record();
    let path = root.join(format!("{}.json", record.id));
    let mut text = "a".repeat(320 * 1024 + 3);
    record.provider_state = Some(serde_json::Value::String(text.clone()));
    store.save(record.clone()).await.unwrap();
    for edit in ["scattered", "grow", "shrink", "identical"] {
        let mut reader = fs::File::open(&path).unwrap();
        let before = serde_json::to_vec(&record).unwrap();
        match edit {
            "scattered" => {
                for offset in [0, 16383, 91765, text.len() - 3] {
                    text.replace_range(offset..offset + 2, "xy");
                }
            }
            "grow" => text.push_str(&"\"🦀\n".repeat(4096)),
            "shrink" => text.truncate(290 * 1024 - 1),
            _ => {}
        }
        record.provider_state = Some(serde_json::Value::String(text.clone()));
        store.save(record.clone()).await.unwrap();
        let mut pinned = Vec::new();
        reader.read_to_end(&mut pinned).unwrap();
        assert!(pinned == before, "an already-open reader saw a mutation");
        assert!(fs::read(&path).unwrap() == serde_json::to_vec(&record).unwrap());
    }
    store.close().await.unwrap();
    let reopened = JsonConversationStore::open(&root).await.unwrap();
    assert!(reopened.load().await.unwrap() == vec![record]);
    reopened.close().await.unwrap();
}

#[tokio::test]
async fn unsafe_or_corrupt_deletion_manifests_fail_closed_without_removing_transcripts() {
    for kind in ["corrupt", "symlink", "public", "wrong-id"] {
        let root = directory();
        let store = JsonConversationStore::open(root.path()).await.unwrap();
        let record = empty_record();
        store.save(record.clone()).await.unwrap();
        let transcript = root.path().join(format!("{}.json", record.id));
        let original = fs::read(&transcript).unwrap();
        let manifest = root.path().join(format!(".{}.deleting", record.id));
        if kind == "symlink" {
            symlink(&transcript, &manifest).unwrap();
        } else {
            let data = if kind == "corrupt" {
                b"not a cleanup manifest".to_vec()
            } else {
                serde_json::to_vec(&exec_agent::storage::DeletionManifest {
                    id: if kind == "wrong-id" {
                        new_id()
                    } else {
                        record.id.clone()
                    },
                    parent_id: None,
                    resources: vec![],
                })
                .unwrap()
            };
            fs::write(&manifest, data).unwrap();
            fs::set_permissions(
                &manifest,
                fs::Permissions::from_mode(if kind == "public" { 0o644 } else { 0o600 }),
            )
            .unwrap();
        }
        assert!(store.load_deletions().await.is_err());
        assert!(store.save(record.clone()).await.is_err());
        assert!(store.delete(record.id.clone()).await.is_err());
        assert!(
            AgentManager::open(store, |_| (FakeProvider::new(vec![]), vec![]))
                .await
                .is_err()
        );
        assert_eq!(fs::read(&transcript).unwrap(), original);
        assert!(fs::symlink_metadata(&manifest).is_ok());
        // Failed restore released profile ownership, without quarantining unknown data.
        let store = JsonConversationStore::open(root.path()).await.unwrap();
        store.close().await.unwrap();
    }
}

#[tokio::test]
async fn deletion_intent_is_immutable_and_blocks_transcript_resurrection_until_completion() {
    use exec_agent::storage::DeletionManifest;
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let record = empty_record();
    store.save(record.clone()).await.unwrap();
    let manifest = DeletionManifest {
        id: record.id.clone(),
        parent_id: None,
        resources: vec![ResourceRef {
            id: new_id(),
            call_id: String::new(),
            kind: ResourceKind::Image,
        }],
    };
    store.prepare_delete(manifest.clone()).await.unwrap();
    assert!(store.complete_delete(record.id.clone()).await.is_err());
    let mut changed = manifest.clone();
    changed.resources.clear();
    assert!(store.prepare_delete(changed).await.is_err());
    assert!(store.save(record.clone()).await.is_err());
    assert_eq!(
        store.load_deletions().await.unwrap(),
        vec![manifest.clone()]
    );
    store.delete(record.id.clone()).await.unwrap();
    store.close().await.unwrap();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    assert_eq!(
        store.load_deletions().await.unwrap(),
        vec![manifest.clone()]
    );
    assert!(store.load().await.unwrap().is_empty());
    assert!(store.save(record.clone()).await.is_err());
    store.prepare_delete(manifest).await.unwrap(); // Explicit confirmation, not overwrite.
    store.delete(record.id.clone()).await.unwrap();
    store.complete_delete(record.id.clone()).await.unwrap();
    assert!(store.load_deletions().await.unwrap().is_empty());
    assert!(store.delete(record.id).await.is_err());
    store.close().await.unwrap();
}

#[test]
fn cleanup_ledgers_are_versioned_bounded_and_cannot_duplicate_usable_resources() {
    let mut record = empty_record();
    let resource = ResourceRef {
        id: new_id(),
        call_id: String::new(),
        kind: ResourceKind::Image,
    };
    record.cleanup_resources.push(resource.clone());
    assert!(record.validate().is_err());
    record.version = 12;
    record.validate().unwrap();
    record.resources.push(resource.clone());
    assert!(record.validate().is_err());
    record.resources.clear();
    record.cleanup_resources[0].call_id = "not-context".into();
    assert!(record.validate().is_err());
    record.cleanup_resources[0].call_id.clear();
    record.cleanup_resources = (0..4097)
        .map(|_| ResourceRef {
            id: new_id(),
            ..resource.clone()
        })
        .collect();
    assert!(record.validate().is_err());
}

#[tokio::test]
async fn completed_conversations_round_trip_continue_and_delete_durably() {
    let root = directory();
    let profile = root.path().join("profile");
    let p = FakeProvider::new(vec![answer(), answer()]);
    let manager = AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
        (p.clone(), vec![])
    })
    .await
    .unwrap();
    let a = manager.create(options(p.clone(), vec![])).await.unwrap();
    let b = manager.create(options(p, vec![])).await.unwrap();
    tokio::join!(
        complete(a.submit("First".into()).unwrap()),
        complete(b.submit("Second".into()).unwrap())
    );
    let expected = a.snapshot();
    manager.close().await.unwrap();
    assert!(a.submit("Stale".into()).is_err());
    let p = FakeProvider::new(vec![answer()]);
    let restored = AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
        (p.clone(), vec![])
    })
    .await
    .unwrap();
    assert_eq!(p.count(), 0);
    assert_eq!(restored.list().unwrap().len(), 2);
    assert_eq!(restored.get(&a.id).unwrap().snapshot(), expected);
    complete(
        restored
            .get(&a.id)
            .unwrap()
            .submit("Continue explicitly".into())
            .unwrap(),
    )
    .await;
    assert_eq!(
        p.requests.lock().unwrap()[0].messages,
        vec![
            ContextMessage::User {
                text: "First".into()
            },
            ContextMessage::Assistant {
                text: "Completed answer".into(),
                calls: vec![]
            },
            ContextMessage::User {
                text: "Continue explicitly".into()
            },
            ContextMessage::ToolAvailability {
                enabled: vec!["delegate".into()]
            }
        ]
    );
    let old = restored.get(&b.id).unwrap();
    restored.delete(&b.id).await.unwrap();
    assert!(old.submit("Resurrect".into()).is_err());
    restored.close().await.unwrap();
    let store = JsonConversationStore::open(&profile).await.unwrap();
    assert_eq!(
        store
            .load()
            .await
            .unwrap()
            .iter()
            .map(|r| &r.id)
            .collect::<Vec<_>>(),
        vec![&a.id]
    );
    assert_eq!(
        fs::metadata(profile.join(format!("{}.json", a.id)))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    assert_eq!(
        fs::metadata(&profile).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert!(
        fs::read_dir(&profile).unwrap().all(|e| !e
            .unwrap()
            .file_name()
            .to_string_lossy()
            .ends_with(".tmp"))
    );
    store.close().await.unwrap();
}
#[tokio::test]
async fn crash_fixture() {
    let Ok(profile) = std::env::var("EXEC_TEST_CRASH_PROFILE") else {
        return;
    };
    let phase = std::env::var("EXEC_TEST_CRASH_PHASE").unwrap();
    let partial = phase == "partial";
    let p = FakeProvider::new(vec![script(move |_| {
        Box::pin(async_stream::try_stream! {
            if partial{yield ProviderEvent::Text("Saved partial response".into());std::process::exit(0);}
            yield call("first");yield call("second");yield ProviderEvent::Done;
        })
    })]);
    let effect = std::path::Path::new(&profile)
        .parent()
        .unwrap()
        .join("effect");
    let tools = vec![tool(
        if phase == "approval" {
            Some("Approve test effect")
        } else {
            None
        },
        move |_| {
            let effect = effect.clone();
            async move {
                tokio::fs::write(effect, "executed once").await.unwrap();
                std::process::exit(0);
            }
        },
    )];
    let manager = AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
        (p.clone(), tools.clone())
    })
    .await
    .unwrap();
    let c = manager.create(options(p, tools)).await.unwrap();
    let run = c.submit("Start test operation".into()).unwrap();
    if phase == "approval" {
        approval(&c).await;
        std::process::exit(0);
    }
    complete(run).await;
    panic!("Fixture missed crash boundary");
}
async fn crash_restart(phase: &str) {
    let root = directory();
    let profile = root.path().join("profile");
    let mut child = tokio::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "crash_fixture", "--nocapture"])
        .env_clear()
        .env("EXEC_TEST_CRASH_PROFILE", &profile)
        .env("EXEC_TEST_CRASH_PHASE", phase)
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    assert!(
        tokio::time::timeout(std::time::Duration::from_secs(8), child.wait())
            .await
            .unwrap()
            .unwrap()
            .success()
    );
    assert!(JsonConversationStore::open(&profile).await.is_err());
    assert!(
        fs::read_to_string(profile.join(".lock/owner"))
            .unwrap()
            .contains("PID:")
    );
    fs::remove_dir_all(profile.join(".lock")).unwrap();
    let p = FakeProvider::new(vec![answer()]);
    let manager = AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
        (
            p.clone(),
            vec![tool(None, |_| async { panic!("recovery replayed a tool") })],
        )
    })
    .await
    .unwrap();
    let saved = manager.list().unwrap().remove(0);
    assert_eq!(p.count(), 0);
    assert_eq!(
        saved.operation.as_ref().unwrap().state,
        OperationState::Interrupted
    );
    assert!(saved.approval.is_none());
    assert!(saved.active_tool_call_id.is_none());
    let c = manager.get(&saved.id).unwrap();
    assert!(!c.resolve_approval(&saved.operation.as_ref().unwrap().id, "old", true));
    if phase == "partial" {
        assert!(
            matches!(&saved.messages[1],Message::Assistant{text,status:MessageStatus::Interrupted,..} if text=="Saved partial response")
        );
    } else {
        assert_eq!(
            outcomes(&c),
            [
                if phase == "tool" {
                    ToolOutcome::Interrupted
                } else {
                    ToolOutcome::NotExecuted
                },
                ToolOutcome::NotExecuted
            ]
        );
        if phase == "tool" {
            assert!(saved.messages[2].text().contains("may have had effects"));
            assert_eq!(
                fs::read_to_string(root.path().join("effect")).unwrap(),
                "executed once"
            );
        } else {
            assert!(!root.path().join("effect").exists());
        }
    }
    manager.close().await.unwrap();
    let again = AgentManager::open(JsonConversationStore::open(&profile).await.unwrap(), |_| {
        (p.clone(), vec![])
    })
    .await
    .unwrap();
    let c = again.get(&saved.id).unwrap();
    assert_eq!(c.snapshot(), saved);
    complete(c.submit("New instruction".into()).unwrap()).await;
    assert_eq!(p.count(), 1);
    {
        let requests = p.requests.lock().unwrap();
        if phase == "partial" {
            assert!(matches!(
                &requests[0].messages[2],
                ContextMessage::Assistant { text, calls }
                if text.contains("was interrupted before completion")
                    && text.ends_with("Saved partial response") && calls.is_empty()
            ));
        } else {
            assert_eq!(
                requests[0]
                    .messages
                    .iter()
                    .filter(|m| matches!(m, ContextMessage::Tool { .. }))
                    .count(),
                2
            );
        }
    }
    again.close().await.unwrap();
}
#[tokio::test]
async fn abrupt_restart_at_partial_boundary_never_replays() {
    crash_restart("partial").await;
}
#[tokio::test]
async fn abrupt_restart_at_approval_boundary_never_replays() {
    crash_restart("approval").await;
}
#[tokio::test]
async fn abrupt_restart_at_tool_boundary_never_replays() {
    crash_restart("tool").await;
}
#[tokio::test]
async fn exclusive_profile_ownership_and_independent_queued_records() {
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    assert!(JsonConversationStore::open(root.path()).await.is_err());
    let a = empty_record();
    let b = empty_record();
    let (a_save, b_save) = tokio::join!(store.save(a.clone()), store.save(b.clone()));
    a_save.unwrap();
    b_save.unwrap();
    assert_eq!(store.load().await.unwrap().len(), 2);
    store.close().await.unwrap();
    assert!(store.save(a).await.is_err());
    let reopened = JsonConversationStore::open(root.path()).await.unwrap();
    assert_eq!(reopened.load().await.unwrap().len(), 2);
    reopened.close().await.unwrap();
}
#[tokio::test]
async fn corrupt_and_unsupported_records_are_retained_without_overwrite() {
    let root = directory();
    let record = empty_record();
    let path = root.path().join(format!("{}.json", record.id));
    fs::write(&path, "{invalid JSON").unwrap();
    let p = FakeProvider::new(vec![]);
    let manager = AgentManager::open(
        JsonConversationStore::open(root.path()).await.unwrap(),
        |_| (p.clone(), vec![]),
    )
    .await
    .unwrap();
    assert_eq!(manager.unreadable_sessions(), vec![record.id.clone()]);
    assert!(manager.get(&record.id).is_err());
    manager.close().await.unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), "{invalid JSON");
    assert_eq!(p.count(), 0);
    let mut record = record;
    record.version = 999;
    fs::write(path, serde_json::to_vec(&record).unwrap()).unwrap();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    assert!(store.load().await.is_err());
    store.close().await.unwrap();
}
#[tokio::test]
async fn linked_checkpoints_refused_and_invalid_save_preserves_previous_data() {
    let root = directory();
    let profile = root.path().join("profile");
    let store = JsonConversationStore::open(&profile).await.unwrap();
    let record = empty_record();
    store.save(record.clone()).await.unwrap();
    let path = profile.join(format!("{}.json", record.id));
    let before = fs::read(&path).unwrap();
    let mut invalid = record;
    invalid.version = 999;
    assert!(store.save(invalid).await.is_err());
    assert_eq!(fs::read(path).unwrap(), before);
    let outside = root.path().join("outside");
    fs::write(&outside, &before).unwrap();
    symlink(&outside, profile.join(format!("{}.json", new_id()))).unwrap();
    assert!(store.load().await.is_err());
    assert_eq!(fs::read(outside).unwrap(), before);
    store.close().await.unwrap();
}
#[test]
fn validation_rejects_orphan_duplicate_and_unpaired_terminal_results() {
    let mut record = empty_record();
    for field in ["operation", "executingToolID"] {
        let mut value = serde_json::to_value(&record).unwrap();
        value.as_object_mut().unwrap().remove(field);
        assert!(serde_json::from_value::<ConversationRecord>(value).is_err());
    }
    record.configuration.as_mut().unwrap().instructions_frozen = true;
    record.operation = Some(Operation {
        id: new_id(),
        state: OperationState::Running,
        kind: None,
        error: None,
    });
    record.messages = vec![
        Message::User {
            audio_account: None,
            audio: vec![],
            paste_ranges: vec![],
            files: vec![],
            images: vec![],
            id: new_id(),
            text: "Hi".into(),
        },
        Message::Assistant {
            id: new_id(),
            text: String::new(),
            calls: vec![ToolCall {
                id: "call".into(),
                name: "effect".into(),
                arguments: Default::default(),
            }],
            status: MessageStatus::Completed,
        },
    ];
    record.validate().unwrap();
    let mut terminal = record.clone();
    terminal.operation.as_mut().unwrap().state = OperationState::Completed;
    assert!(terminal.validate().is_err());
    let mut wrong = record.clone();
    wrong.executing_tool_id = Some("unknown".into());
    assert!(wrong.validate().is_err());
    record.messages.push(Message::Tool {
        id: new_id(),
        call_id: "wrong".into(),
        details: None,
        text: "done".into(),
        outcome: ToolOutcome::Completed,
    });
    assert!(record.validate().is_err());
    if let Some(Message::Tool { call_id, .. }) = record.messages.last_mut() {
        *call_id = "call".into();
    }
    record.validate().unwrap();
    record
        .messages
        .push(record.messages.last().unwrap().clone());
    assert!(record.validate().is_err());
}
#[tokio::test]
async fn checkpoint_failure_before_inference_blocks_later_submissions() {
    let p = FakeProvider::new(vec![]);
    let writes = Arc::new(AtomicUsize::new(0));
    let count = writes.clone();
    let mut config = options(p.clone(), vec![]);
    config.checkpoint = Some(checkpoint(move |_| {
        count.fetch_add(1, Ordering::SeqCst);
        async { Err(Error::Tool("raw private storage path".into())) }
    }));
    let c = Conversation::new(config, None).unwrap();
    assert_eq!(
        complete(c.submit("Hi".into()).unwrap()).await.state,
        OperationState::Failed
    );
    assert_eq!(p.count(), 0);
    assert_eq!(writes.load(Ordering::SeqCst), 1);
    assert!(c.submit("Retry".into()).is_err());
    assert!(
        !serde_json::to_string(&c.snapshot())
            .unwrap()
            .contains("raw private")
    );
}
async fn failed_execution_boundary(intent: bool) {
    let durable = Arc::new(Mutex::new(None));
    let saved = durable.clone();
    let executions = Arc::new(AtomicUsize::new(0));
    let count = executions.clone();
    let mut config = options(
        FakeProvider::new(vec![response(vec![
            call("first"),
            call("second"),
            ProviderEvent::Done,
        ])]),
        vec![tool(None, move |_| {
            count.fetch_add(1, Ordering::SeqCst);
            async { Ok("effect".into()) }
        })],
    );
    config.checkpoint = Some(checkpoint(move |record| {
        let saved = saved.clone();
        async move {
            if (intent && record.executing_tool_id.is_some())
                || (!intent
                    && record
                        .messages
                        .iter()
                        .any(|m| matches!(m, Message::Tool { .. })))
            {
                return Err(Error::Internal);
            }
            *saved.lock().unwrap() = Some(record);
            Ok(())
        }
    }));
    let c = Conversation::new(config, None).unwrap();
    assert_eq!(
        complete(c.submit("Act".into()).unwrap()).await.state,
        OperationState::Failed
    );
    assert_eq!(executions.load(Ordering::SeqCst), usize::from(!intent));
    let recovered = Conversation::new(
        options(FakeProvider::new(vec![]), vec![]),
        durable.lock().unwrap().clone(),
    )
    .unwrap();
    assert_eq!(
        outcomes(&recovered),
        [
            if intent {
                ToolOutcome::NotExecuted
            } else {
                ToolOutcome::Interrupted
            },
            ToolOutcome::NotExecuted
        ]
    );
}
#[tokio::test]
async fn failed_intent_checkpoint_preserves_honest_recovery() {
    failed_execution_boundary(true).await;
}
#[tokio::test]
async fn failed_result_checkpoint_preserves_honest_recovery() {
    failed_execution_boundary(false).await;
}
#[tokio::test]
async fn terminal_success_waits_for_save_and_failed_ack_is_not_retried() {
    let entered = CancellationToken::new();
    let allow = CancellationToken::new();
    let saved = entered.clone();
    let held = allow.clone();
    let attempts = Arc::new(AtomicUsize::new(0));
    let count = attempts.clone();
    let mut config = options(FakeProvider::new(vec![answer()]), vec![]);
    config.checkpoint = Some(checkpoint(move |r| {
        let saved = saved.clone();
        let held = held.clone();
        let count = count.clone();
        async move {
            if r.operation
                .as_ref()
                .is_some_and(|o| o.state == OperationState::Completed)
            {
                count.fetch_add(1, Ordering::SeqCst);
                saved.cancel();
                held.cancelled().await;
                return Err(Error::Internal);
            }
            Ok(())
        }
    }));
    let c = Conversation::new(config, None).unwrap();
    let run = c.submit("Hi".into()).unwrap();
    entered.cancelled().await;
    assert!(c.busy());
    assert_ne!(
        c.snapshot().operation.unwrap().state,
        OperationState::Completed
    );
    assert!(!c.cancel(&run.operation_id));
    allow.cancel();
    assert_eq!(complete(run).await.state, OperationState::Failed);
    assert_eq!(attempts.load(Ordering::SeqCst), 1);
}
#[tokio::test]
async fn saved_checkpoint_with_failed_ack_is_inspected_never_replayed() {
    let root = directory();
    let store = JsonConversationStore::open(root.path()).await.unwrap();
    let saving = store.clone();
    let p = FakeProvider::new(vec![response(vec![
        call("first"),
        call("second"),
        ProviderEvent::Done,
    ])]);
    let mut config = options(
        p.clone(),
        vec![tool(None, |_| async {
            panic!("failed acknowledgement executed work")
        })],
    );
    config.checkpoint = Some(checkpoint(move |r| {
        let store = saving.clone();
        async move {
            let fail = r.executing_tool_id.is_some();
            store.save(r).await?;
            if fail { Err(Error::Internal) } else { Ok(()) }
        }
    }));
    let c = Conversation::new(config, None).unwrap();
    assert_eq!(
        complete(c.submit("Act".into()).unwrap()).await.state,
        OperationState::Failed
    );
    assert_eq!(p.count(), 1);
    store.close().await.unwrap();
    let manager = AgentManager::open(
        JsonConversationStore::open(root.path()).await.unwrap(),
        |_| (FakeProvider::new(vec![]), vec![]),
    )
    .await
    .unwrap();
    assert_eq!(
        outcomes(&manager.get(&c.id).unwrap()),
        [ToolOutcome::Interrupted, ToolOutcome::NotExecuted]
    );
    manager.close().await.unwrap();
}
#[tokio::test]
async fn manager_refuses_close_during_execution_and_closes_retained_references() {
    let entered = CancellationToken::new();
    let manager = AgentManager::default();
    let c = manager
        .create(options(
            FakeProvider::new(vec![waiting(entered.clone())]),
            vec![],
        ))
        .await
        .unwrap();
    let run = c.submit("Wait".into()).unwrap();
    entered.cancelled().await;
    assert!(manager.close().await.is_err());
    c.cancel(&run.operation_id);
    complete(run).await;
    manager.close().await.unwrap();
    assert!(c.submit("Stale".into()).is_err());
    assert!(manager.get(&c.id).is_err());
}
