mod support;
use exec_agent::{
    Error, core::*, manager::AgentManager, service::*, storage::JsonConversationStore,
};
use serde_json::json;
use std::time::Duration;
use support::{client::AgentClient, *};

async fn quick(client: &AgentClient) -> String {
    let created = client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({
                "model":"fake", "workspace":null, "temporary":true
            })),
        )
        .await
        .unwrap();
    assert_eq!(created["metadata"]["temporary"], true);
    created["id"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn temporary_family_runs_tools_and_syncs_by_id_but_never_enters_history() {
    let profile = directory();
    let provider = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::ToolCall(ToolCall {
                id: "delegate-one".into(),
                name: "delegate".into(),
                arguments: json!({"task":"Test the tool", "title":"Tool test"})
                    .as_object()
                    .unwrap()
                    .clone(),
            }),
            ProviderEvent::Done,
        ]),
        response(vec![call("child-tool"), ProviderEvent::Done]),
    ]);
    let (started, mut child) = tokio::sync::mpsc::channel(1);
    let action = tool(None, move |context| {
        let started = started.clone();
        async move {
            started.send(context.conversation_id).await.unwrap();
            context.cancel.cancelled().await;
            Err(Error::Cancelled)
        }
    });
    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![action.clone()]),
    )
    .await
    .unwrap();
    let service = start_service(ServiceOptions {
        manager: manager.clone(),
        provider: provider.clone(),
        tools: vec![action],
        address: "127.0.0.1:0".parse().unwrap(),
        access: http_access(),
    })
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    assert!(client.library().await.unwrap().automatic_titles);
    let id = quick(&client).await;
    client.submit(&id, "Delegate this").await.unwrap();
    let child = tokio::time::timeout(Duration::from_secs(5), child.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(provider.count(), 2);
    assert!(client.get(&id).await.unwrap().metadata.title.is_none());
    let metadata = client.get(&child).await.unwrap().metadata;
    assert!(metadata.temporary);
    assert_eq!(metadata.parent.unwrap().session_id, id);
    assert_eq!(client.list().await.unwrap(), json!([]));
    assert!(manager.list().unwrap().is_empty());
    let sync = client
        .call("GET", &format!("/v1/conversations/{id}/sync"), None)
        .await
        .unwrap();
    assert_eq!(sync["snapshot"]["id"], id);
    assert_eq!(sync["snapshot"]["messages"][0]["text"], "Delegate this");
    client.delete(&id).await.unwrap();
    for deleted in [&id, &child] {
        assert!(matches!(client.get(deleted).await, Err(Error::Api(404))));
    }
    service.close().await.unwrap();
}

#[tokio::test]
async fn restart_removes_temporary_transcript_and_file_but_keeps_ordinary_history() {
    let profile = directory();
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
    let ordinary = client
        .call(
            "POST",
            "/v1/conversations",
            Some(json!({"model":"fake", "workspace":null})),
        )
        .await
        .unwrap();
    assert!(ordinary["metadata"].get("temporary").is_none());
    let id = quick(&client).await;
    let file = client
        .call(
            "POST",
            &format!("/v1/conversations/{id}/files"),
            Some(json!({"name":"note.txt", "base64":"bm90ZQ=="})),
        )
        .await
        .unwrap();
    let index = profile
        .path()
        .join("session-files")
        .join(format!("{}.json", file["id"].as_str().unwrap()));
    let transcript = profile
        .path()
        .join("conversations")
        .join(format!("{id}.json"));
    service.close().await.unwrap();
    assert!(index.is_file() && transcript.is_file());

    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    assert!(matches!(client.get(&id).await, Err(Error::Api(404))));
    assert!(!index.exists() && !transcript.exists());
    let history = client.list().await.unwrap();
    assert_eq!(history.as_array().unwrap().len(), 1);
    assert_eq!(history[0]["id"], ordinary["id"]);
    service.close().await.unwrap();
}

#[tokio::test]
async fn restart_does_not_retry_pending_child_deletion() {
    use exec_agent::storage::{ConversationStore, DeletionManifest};

    let profile = directory();
    let store = JsonConversationStore::open(profile.path()).await.unwrap();
    let provider = FakeProvider::new(vec![]);
    let mut parent = conversation(provider.clone(), vec![]).record();
    parent.metadata.temporary = true;
    let id = parent.id.clone();
    store.save(parent).await.unwrap();
    // The child's transcript was removed but cleanup was not acknowledged.
    store
        .prepare_delete(DeletionManifest {
            id: new_id(),
            parent_id: Some(id.clone()),
            resources: vec![],
        })
        .await
        .unwrap();
    store.close().await.unwrap();

    let store = JsonConversationStore::open(profile.path()).await.unwrap();
    let manager = AgentManager::open(store.clone(), |_| (provider.clone(), vec![]))
        .await
        .unwrap();
    assert!(manager.get(&id).is_ok());
    assert_eq!(store.load_deletions().await.unwrap().len(), 1);
    manager.delete(&id).await.unwrap();
    assert!(store.load_deletions().await.unwrap().is_empty());
    manager.close().await.unwrap();
}
