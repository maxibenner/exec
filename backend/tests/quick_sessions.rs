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
    let index = profile.path().join("sessions").join(&id).join(
        file["path"]
            .as_str()
            .unwrap()
            .strip_prefix("$SESSION/")
            .unwrap(),
    );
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

#[tokio::test]
async fn promotion_keeps_one_durable_transcript_and_rejects_stale_discard() {
    let profile = directory();
    let provider = FakeProvider::new(vec![answer()]);
    let start = || {
        start_persistent_service(
            profile.path(),
            provider.clone(),
            false,
            "127.0.0.1:0".parse().unwrap(),
            http_access(),
        )
    };
    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let id = quick(&client).await;
    client.submit(&id, "Inspect this file").await.unwrap();
    let before = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let snapshot = client.get(&id).await.unwrap();
            if snapshot
                .operation
                .as_ref()
                .is_some_and(|op| !op.state.active())
            {
                break snapshot;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    for _ in 0..2 {
        let saved = client
            .call(
                "POST",
                &format!("/v1/conversations/{id}/promote"),
                Some(json!({})),
            )
            .await
            .unwrap();
        assert_eq!(saved["id"], id);
        assert_eq!(saved["metadata"]["title"], "Inspect this file");
        assert_eq!(saved["messages"], json!(before.messages));
    }
    assert!(matches!(
        client
            .call("DELETE", &format!("/v1/conversations/{id}/temporary"), None)
            .await,
        Err(Error::Api(409))
    ));
    let other = quick(&client).await;
    client
        .call(
            "DELETE",
            &format!("/v1/conversations/{other}/temporary"),
            None,
        )
        .await
        .unwrap();
    assert!(matches!(client.get(&other).await, Err(Error::Api(404))));
    service.close().await.unwrap();
    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    assert_eq!(client.list().await.unwrap().as_array().unwrap().len(), 1);
    assert!(!client.get(&id).await.unwrap().metadata.temporary);
    assert_eq!(provider.count(), 1);
    service.close().await.unwrap();
}

#[tokio::test]
async fn promotion_preserves_an_active_turn_without_waiting_or_replaying() {
    let profile = directory();
    let entered = tokio_util::sync::CancellationToken::new();
    let provider = FakeProvider::new(vec![waiting(entered.clone())]);
    let service = start_persistent_service(
        profile.path(),
        provider.clone(),
        false,
        "127.0.0.1:0".parse().unwrap(),
        http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let id = quick(&client).await;
    let operation = client.submit(&id, "Keep running").await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    let promoted = tokio::time::timeout(
        Duration::from_secs(5),
        client.call(
            "POST",
            &format!("/v1/conversations/{id}/promote"),
            Some(json!({})),
        ),
    )
    .await
    .unwrap()
    .unwrap();
    assert_eq!(promoted["operation"]["id"], operation);
    assert_eq!(promoted["operation"]["state"], "running");
    assert_eq!(promoted["messages"][0]["text"], "Keep running");
    assert_eq!(client.list().await.unwrap()[0]["id"], id);
    assert_eq!(provider.count(), 1);
    client.cancel(&id, &operation).await.unwrap();
    service.close().await.unwrap();
}
