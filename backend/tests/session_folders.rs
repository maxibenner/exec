#[path = "support/gated_store.rs"]
#[allow(dead_code)]
mod gated_store;
mod support;
use exec_agent::{
    Error,
    core::*,
    manager::AgentManager,
    service::start_persistent_service,
    storage::{ConversationStore, JsonConversationStore},
};
use gated_store::{GatedStore, Write, entered, eventually};
use serde_json::json;
use std::sync::atomic::Ordering;
use support::{client::AgentClient, *};

#[tokio::test]
async fn ordered_folders_survive_restart_and_do_not_own_sessions() {
    let profile = directory();
    let workspace = directory();
    let start = || {
        start_persistent_service(
            profile.path(),
            FakeProvider::new(vec![]),
            false,
            "127.0.0.1:0".parse().unwrap(),
            http_access(),
        )
    };
    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let path = workspace.path().to_str().unwrap();
    let a = client.create("fake", path).await.unwrap();
    let b = client.create("fake", path).await.unwrap();
    let folders = json!([
        {"id":new_id(), "name":"Empty", "sessions":[]},
        {"id":new_id(), "name":"Work", "sessions":[b.id, a.id]}
    ]);
    client
        .call("PATCH", "/v1/library", Some(json!({"folders":folders})))
        .await
        .unwrap();
    client
        .call("PATCH", "/v1/library", Some(json!({"order":[a.id,b.id]})))
        .await
        .unwrap();
    service.close().await.unwrap();

    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    assert_eq!(json!(library.folders), folders);
    assert_eq!(client.list().await.unwrap()[0]["id"], a.id);
    library.folders.swap(0, 1);
    library.folders[0].name = "Renamed".into();
    library.folders[0].sessions.pop();
    library.folders[1].sessions.push(a.id.clone());
    assert_eq!(
        client.update_library(library.clone()).await.unwrap(),
        library
    );
    client.delete(&b.id).await.unwrap();
    library.folders[0].sessions.clear();
    assert_eq!(client.library().await.unwrap(), library);
    client
        .call("PATCH", "/v1/library", Some(json!({"folders":[]})))
        .await
        .unwrap();
    assert_eq!(client.get(&a.id).await.unwrap(), a);
    service.close().await.unwrap();
}

#[tokio::test]
async fn invalid_folders_and_child_assignments_are_rejected_atomically() {
    let manager = AgentManager::default();
    let provider = FakeProvider::new(vec![]);
    let root = manager
        .create(options(provider.clone(), vec![]))
        .await
        .unwrap();
    let mut child = options(provider, vec![]);
    child.metadata.parent = Some(SessionParent {
        session_id: root.id.clone(),
        operation_id: new_id(),
        tool_call_id: "call".into(),
    });
    let child = manager.create(child).await.unwrap();
    let folder = json!({"id":new_id(), "name":"First", "sessions":[root.id]});
    for invalid in [
        json!({"id":"bad", "name":"Name", "sessions":[]}),
        json!({"id":folder["id"], "name":"Duplicate", "sessions":[]}),
        json!({"id":new_id(), "name":" ", "sessions":[]}),
        json!({"id":new_id(), "name":"Nested", "sessions":[], "folders":[]}),
        json!({"id":new_id(), "name":"Unknown", "sessions":[new_id()]}),
        json!({"id":new_id(), "name":"Child", "sessions":[child.id]}),
        json!({"id":new_id(), "name":"Repeated", "sessions":[root.id]}),
    ] {
        let result = manager
            .patch_library(json!({"automaticTitles":false,"folders":[folder,invalid]}))
            .await;
        assert!(matches!(result, Err(Error::Invalid(_))), "{invalid}");
    }
    assert_eq!(
        manager.library_configuration().unwrap(),
        LibraryConfiguration::default()
    );

    let library = manager
        .patch_library(json!({"folders":[folder]}))
        .await
        .unwrap();
    manager.delete(&child.id).await.unwrap();
    assert_eq!(manager.library_configuration().unwrap(), library);
}

#[tokio::test]
async fn legacy_libraries_default_to_empty_and_oversized_updates_are_rejected() {
    let mut library: LibraryConfiguration = serde_json::from_value(json!({
        "settings":{"systemPrompt":"", "autoApprove":true}, "order":[]
    }))
    .unwrap();
    assert!(library.folders.is_empty());
    library.folders = (0..2048)
        .map(|_| SessionFolder {
            id: new_id(),
            name: "x".repeat(512),
            sessions: vec![],
        })
        .collect();
    let manager = AgentManager::default();
    assert!(matches!(
        manager.update_library(library).await,
        Err(Error::Invalid(_))
    ));
    assert!(manager.library_configuration().unwrap().folders.is_empty());
}

#[tokio::test]
async fn deletion_settles_pending_membership_before_removing_the_root() {
    let root = directory();
    let store = GatedStore::new(JsonConversationStore::open(root.path()).await.unwrap());
    let provider = FakeProvider::new(vec![]);
    let manager = AgentManager::open(store.clone(), |_| (provider.clone(), vec![]))
        .await
        .unwrap();
    let session = manager.create(options(provider, vec![])).await.unwrap();
    let gate = store.gate(Write::Library);
    let owner = manager.clone();
    let patch = json!({"folders":[{"id":new_id(),"name":"New","sessions":[session.id]}]});
    let change = tokio::spawn(async move { owner.patch_library(patch).await });
    entered(&gate).await;
    let owner = manager.clone();
    let delete = tokio::spawn(async move { owner.delete(&session.id).await });
    eventually(|| store.delete_attempts.load(Ordering::SeqCst) == 1).await;
    gate.release.cancel();
    change.await.unwrap().unwrap();
    delete.await.unwrap().unwrap();
    let library = manager.library_configuration().unwrap();
    assert!(library.folders[0].sessions.is_empty());
    assert_eq!(store.load_library().await.unwrap(), library);
    manager.close().await.unwrap();
}

#[tokio::test]
async fn retry_after_restart_clears_membership_even_if_a_library_write_was_uncertain() {
    for lost_add_ack in [false, true] {
        let root = directory();
        let store = GatedStore::new(JsonConversationStore::open(root.path()).await.unwrap());
        let provider = FakeProvider::new(vec![]);
        let manager = AgentManager::open(store.clone(), |_| (provider.clone(), vec![]))
            .await
            .unwrap();
        let session = manager
            .create(options(provider.clone(), vec![]))
            .await
            .unwrap();
        let patch = json!({"folders":[{"id":new_id(),"name":"Work","sessions":[session.id]}]});
        if lost_add_ack {
            *store.fail_after.lock().unwrap() = Some(Write::Library);
            assert_eq!(
                manager.patch_library(patch).await.unwrap_err(),
                Error::Storage
            );
        } else {
            manager.patch_library(patch).await.unwrap();
            // Fail the membership checkpoint after the transcript was removed.
            *store.fail_before.lock().unwrap() = Some(Write::Library);
        }
        assert_eq!(
            manager.delete(&session.id).await.unwrap_err(),
            Error::Storage
        );
        // A known library error must stop deletion before unlinking the transcript.
        let attempted = usize::from(!lost_add_ack);
        assert_eq!(store.delete_attempts.load(Ordering::SeqCst), attempted);
        manager.close().await.unwrap();

        let store = JsonConversationStore::open(root.path()).await.unwrap();
        let manager = AgentManager::open(store.clone(), |_| (provider.clone(), vec![]))
            .await
            .unwrap();
        let mut library = manager.library_configuration().unwrap();
        if lost_add_ack {
            assert_eq!(
                library.folders[0].sessions.as_slice(),
                std::slice::from_ref(&session.id)
            );
        } else {
            assert!(library.folders[0].sessions.is_empty());
        }
        assert_eq!(store.load_deletions().await.unwrap().len(), attempted);
        manager.delete(&session.id).await.unwrap();
        library.folders[0].sessions.clear();
        assert_eq!(store.load_library().await.unwrap(), library);
        assert!(store.load_deletions().await.unwrap().is_empty());
        manager.close().await.unwrap();
    }
}
