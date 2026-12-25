mod support;

use exec_agent::{
    Error,
    core::*,
    manager::AgentManager,
    service::start_persistent_service,
    storage::{ConversationStore, JsonConversationStore},
};
use serde_json::json;
use std::fs;
use support::{client::AgentClient, *};

#[tokio::test]
async fn missing_and_legacy_library_defaults_do_not_change_legacy_sessions() {
    let profile = directory();
    let workspace = directory();
    let provider = FakeProvider::new(vec![]);
    let store = JsonConversationStore::open(profile.path()).await.unwrap();
    let fresh = store.load_library().await.unwrap();
    assert_eq!(fresh.default_disabled_tools, ["shell"]);
    assert_eq!(
        fresh.default_ask_tools.unwrap(),
        [
            "edit_file",
            "show_file",
            "generate_image",
            "take_screenshot"
        ]
    );
    let manager = AgentManager::open(store, |_| (provider.clone(), vec![]))
        .await
        .unwrap();
    let old = manager
        .create(options(provider.clone(), vec![]))
        .await
        .unwrap();
    let old_id = old.id.clone();
    let mut legacy_record = serde_json::to_value(old.record()).unwrap();
    legacy_record["metadata"]
        .as_object_mut()
        .unwrap()
        .remove("disabledTools");
    let mut legacy_library = serde_json::to_value(LibraryConfiguration::default()).unwrap();
    let fields = legacy_library.as_object_mut().unwrap();
    fields.remove("defaultDisabledTools");
    fields.remove("defaultAskTools");
    manager.close().await.unwrap();
    fs::write(
        profile.path().join(format!("{old_id}.json")),
        serde_json::to_vec(&legacy_record).unwrap(),
    )
    .unwrap();
    fs::write(
        profile.path().join("library.json"),
        serde_json::to_vec(&legacy_library).unwrap(),
    )
    .unwrap();

    let manager = AgentManager::open(
        JsonConversationStore::open(profile.path()).await.unwrap(),
        |_| (provider.clone(), vec![]),
    )
    .await
    .unwrap();
    let legacy = manager.library_configuration().unwrap();
    assert_eq!(legacy.default_disabled_tools, ["shell"]);
    assert_eq!(legacy.default_ask_tools, None);
    let old = manager.get(&old_id).unwrap();
    assert_eq!(old.snapshot().metadata.ask_tools, None);
    assert!(old.snapshot().metadata.disabled_tools.is_empty());
    let new = manager
        .create_session(
            provider.clone(),
            vec![],
            Some("fake".into()),
            workspace.path().to_string_lossy().into_owned(),
            None,
            None,
        )
        .await
        .unwrap();
    assert_eq!(new.snapshot().metadata.disabled_tools, ["shell"]);
    assert_eq!(new.snapshot().metadata.ask_tools, None);
    let fork = manager.fork(&old_id, provider, vec![]).await.unwrap();
    assert!(fork.snapshot().metadata.disabled_tools.is_empty());
    assert!(old.snapshot().metadata.disabled_tools.is_empty());
    manager.close().await.unwrap();
}

#[tokio::test]
async fn library_tool_defaults_persist_inherit_and_allow_explicit_empty_override() {
    let profile = directory();
    let workspace = directory();
    let provider = FakeProvider::new(vec![]);
    let mut existing = Vec::<ConversationSnapshot>::new();
    for (defaults, asks) in [
        (json!(["edit_file"]), json!(["unavailable"])),
        (
            json!(["create_illustration", "delegate", "unavailable"]),
            json!(["read_file"]),
        ),
        (json!([]), json!([])),
    ] {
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
        let updated = client
            .call(
                "PATCH",
                "/v1/library",
                Some(json!({"defaultDisabledTools":defaults, "defaultAskTools":asks})),
            )
            .await
            .unwrap();
        assert_eq!(updated["defaultDisabledTools"], defaults);
        assert_eq!(updated["defaultAskTools"], asks);
        // An unrelated patch must not reset an explicit empty selection.
        let updated = client
            .call(
                "PATCH",
                "/v1/library",
                Some(json!({"automaticTitles":false})),
            )
            .await
            .unwrap();
        assert_eq!(updated["defaultDisabledTools"], defaults);
        assert_eq!(updated["defaultAskTools"], asks);
        service.close().await.unwrap();
        let saved: serde_json::Value = serde_json::from_slice(
            &fs::read(profile.path().join("conversations/library.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(saved["defaultDisabledTools"], defaults);
        assert_eq!(saved["defaultAskTools"], asks);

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
        assert_eq!(
            json!(client.library().await.unwrap().default_disabled_tools),
            defaults
        );
        for previous in &existing {
            assert_eq!(client.get(&previous.id).await.unwrap(), *previous);
        }
        let inherited = client
            .create("fake", workspace.path().to_str().unwrap())
            .await
            .unwrap();
        assert_eq!(json!(inherited.metadata.disabled_tools), defaults);
        assert_eq!(json!(inherited.metadata.ask_tools), asks);
        let override_selection: ConversationSnapshot = serde_json::from_value(
            client
                .call(
                    "POST",
                    "/v1/conversations",
                    Some(json!({
                        "model":"fake", "workspace":workspace.path(), "disabledTools":[], "askTools":[]
                    })),
                )
                .await
                .unwrap(),
        )
        .unwrap();
        assert!(override_selection.metadata.disabled_tools.is_empty());
        assert_eq!(override_selection.metadata.ask_tools, Some(vec![]));
        // Library defaults can retain unavailable tools; explicit session requests cannot.
        assert_eq!(
            client
                .call(
                    "POST",
                    "/v1/conversations",
                    Some(json!({
                        "model":"fake", "workspace":workspace.path(),
                        "disabledTools":["unavailable"]
                    })),
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
        existing.extend([inherited, override_selection]);
        service.close().await.unwrap();
    }
}

#[tokio::test]
async fn library_patch_rejects_invalid_tool_lists_without_changing_defaults() {
    let profile = directory();
    let service = start_persistent_service(
        profile.path(),
        FakeProvider::new(vec![]),
        false,
        "127.0.0.1:0".parse().unwrap(),
        http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let original = client.library().await.unwrap();
    // Native clients send explicit presets, even to a host without shell or image generation.
    let created = client.call("POST", "/v1/conversations", Some(json!({
        "model":"fake", "workspace":null,
        "disabledTools":original.default_disabled_tools, "askTools":original.default_ask_tools
    }))).await.unwrap();
    assert_eq!(
        created["metadata"]["askTools"],
        json!([
            "edit_file",
            "generate_image",
            "show_file",
            "take_screenshot"
        ])
    );
    for invalid in [
        json!(null),
        json!("shell"),
        json!([1]),
        json!([""]),
        json!(["shell", "shell"]),
        json!(["bad name"]),
        json!(["bad\0name"]),
        json!(["x".repeat(129)]),
        json!((0..257).map(|i| format!("tool{i}")).collect::<Vec<_>>()),
    ] {
        assert_eq!(
            client
                .call(
                    "PATCH",
                    "/v1/library",
                    Some(json!({"defaultDisabledTools":invalid})),
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
        if !invalid.is_null() {
            assert_eq!(
                client
                    .call(
                        "PATCH",
                        "/v1/library",
                        Some(json!({"defaultAskTools":invalid}))
                    )
                    .await,
                Err(Error::Api(400))
            );
        }
        assert_eq!(client.library().await.unwrap(), original);
    }
    service.close().await.unwrap();
}
