#[allow(dead_code)]
#[path = "support/gated_store.rs"]
mod gated_store;
mod support;
use exec_agent::{
    core::*,
    files::FileStore,
    manager::AgentManager,
    service::*,
    storage::{ConversationStore, JsonConversationStore},
};
use std::{path::PathBuf, sync::Arc};
use support::{client::AgentClient, *};

struct FailingDeleteStore {
    records: Vec<ConversationRecord>,
    attempts: std::sync::Mutex<Vec<String>>,
}
#[async_trait::async_trait]
impl Checkpoint for FailingDeleteStore {
    async fn save(&self, _: ConversationRecord) -> exec_agent::Result<()> {
        Ok(())
    }
}
#[async_trait::async_trait]
impl ConversationStore for FailingDeleteStore {
    async fn load(&self) -> exec_agent::Result<Vec<ConversationRecord>> {
        Ok(self.records.clone())
    }
    async fn prepare_delete(
        &self,
        _: exec_agent::storage::DeletionManifest,
    ) -> exec_agent::Result<()> {
        Ok(()) // This fault fixture has no asset storage or durable writes.
    }
    async fn delete(&self, id: String) -> exec_agent::Result<()> {
        self.attempts.lock().unwrap().push(id);
        Err(exec_agent::Error::Storage)
    }
    async fn close(&self) -> exec_agent::Result<()> {
        Ok(())
    }
}
#[tokio::test]
async fn failed_child_delete_retains_parent_and_never_retries() {
    let provider = FakeProvider::new(vec![]);
    let parent = conversation(provider.clone(), vec![]).record();
    let mut child = parent.clone();
    child.id = new_id();
    child.metadata.parent = Some(SessionParent {
        session_id: parent.id.clone(),
        operation_id: new_id(),
        tool_call_id: "delegate".into(),
    });
    let store = Arc::new(FailingDeleteStore {
        records: vec![parent.clone(), child.clone()],
        attempts: Default::default(),
    });
    let manager = AgentManager::open(store.clone(), |_| (provider.clone(), vec![]))
        .await
        .unwrap();
    assert!(matches!(
        manager.delete(&parent.id).await,
        Err(exec_agent::Error::Storage)
    ));
    assert_eq!(*store.attempts.lock().unwrap(), vec![child.id.clone()]);
    assert!(manager.get(&parent.id).is_ok() && manager.get(&child.id).is_ok());
    manager.close().await.unwrap(); // All catalog reservations were released.
}

#[tokio::test]
async fn deleting_parent_cancels_busy_children_and_preserves_independent_forks() {
    let manager = Arc::new(AgentManager::default());
    let provider = FakeProvider::new(vec![]);
    let parent = manager
        .create(options(provider.clone(), vec![]))
        .await
        .unwrap();
    let entered = tokio_util::sync::CancellationToken::new();
    let mut child_options = options(FakeProvider::new(vec![waiting(entered.clone())]), vec![]);
    child_options.metadata.parent = Some(SessionParent {
        session_id: parent.id.clone(),
        operation_id: new_id(),
        tool_call_id: "delegate".into(),
    });
    let child = manager.create(child_options).await.unwrap();
    let run = child.submit("work".into()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    let fork = manager.fork(&parent.id, provider, vec![]).await.unwrap();
    manager.delete(&parent.id).await.unwrap();
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(manager.list().unwrap().len(), 1);
    assert!(manager.get(&fork.id).is_ok());
}

async fn record_with_assets(profile: &std::path::Path) -> (ConversationRecord, Vec<PathBuf>) {
    let c = conversation(
        FakeProvider::new(vec![
            response(vec![call("asset"), ProviderEvent::Done]),
            answer(),
        ]),
        vec![],
    );
    complete(c.submit("resource fixture".into()).unwrap()).await;
    let record = c.record();
    let root = profile.join("sessions").join(&record.id);
    std::fs::create_dir_all(&root).unwrap();
    use std::os::unix::fs::PermissionsExt;
    for dir in [root.as_path(), root.parent().unwrap()] {
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    let paths = vec![
        root.join("notes.txt"),
        root.join("image.png"),
        root.join("log"),
    ];
    for path in &paths {
        std::fs::write(path, "content").unwrap();
    }
    (record, paths)
}
async fn persistent(profile: &std::path::Path) -> Service {
    start_persistent_service(
        profile,
        FakeProvider::new(vec![]),
        false,
        "127.0.0.1:0".parse().unwrap(),
        http_access(),
    )
    .await
    .unwrap()
}

#[tokio::test]
async fn lost_unlink_acknowledgement_is_explicitly_recoverable_in_process_and_after_restart() {
    use gated_store::{GatedStore, Write};
    use std::sync::atomic::Ordering;
    for retry_before_restart in [false, true] {
        let profile = directory();
        let (record, paths) = record_with_assets(profile.path()).await;
        let store = GatedStore::new(
            JsonConversationStore::open(profile.path().join("conversations"))
                .await
                .unwrap(),
        );
        store.save(record.clone()).await.unwrap();
        let manager = AgentManager::open(store.clone(), |_| (FakeProvider::new(vec![]), vec![]))
            .await
            .unwrap();
        manager
            .attach_files(
                FileStore::open(profile.path().join("sessions"))
                    .await
                    .unwrap(),
            )
            .unwrap();
        *store.fail_after.lock().unwrap() = Some(Write::Delete);
        assert_eq!(
            manager.delete(&record.id).await.unwrap_err(),
            exec_agent::Error::Storage
        );
        assert_eq!(store.delete_attempts.load(Ordering::SeqCst), 1);
        assert!(store.load().await.unwrap().is_empty());
        assert_eq!(store.load_deletions().await.unwrap()[0].resources.len(), 0);
        assert!(manager.snapshot(&record.id).is_ok());
        assert!(
            manager
                .get(&record.id)
                .unwrap()
                .submit("must stay disposed".into())
                .is_err()
        );
        assert!(paths.iter().all(|p| p.exists()));
        if retry_before_restart {
            manager.delete(&record.id).await.unwrap();
            assert!(manager.snapshot(&record.id).is_err());
            assert_eq!(store.delete_attempts.load(Ordering::SeqCst), 2);
            assert!(paths.iter().all(|p| !p.exists()));
            manager.close().await.unwrap();
            continue;
        }
        manager.close().await.unwrap();
        let service = persistent(profile.path()).await;
        let client = AgentClient::new(service.address).unwrap();
        assert!(paths.iter().all(|p| p.exists()));
        assert!(
            client
                .list()
                .await
                .unwrap()
                .as_array()
                .unwrap()
                .iter()
                .any(|r| r["id"] == record.id)
        );
        client.delete(&record.id).await.unwrap();
        assert!(paths.iter().all(|p| !p.exists()));
        service.close().await.unwrap();
        let store = JsonConversationStore::open(profile.path().join("conversations"))
            .await
            .unwrap();
        assert!(store.load_deletions().await.unwrap().is_empty());
        assert!(
            store.delete(record.id.clone()).await.is_err(),
            "missing records without owned intent are not retried"
        );
        ConversationStore::close(store.as_ref()).await.unwrap();
    }
}
