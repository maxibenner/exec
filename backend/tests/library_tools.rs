mod support;

use exec_agent::{
    Error,
    core::*,
    manager::AgentManager,
    service::start_persistent_service,
    storage::{ConversationStore, JsonConversationStore},
};
use futures_util::StreamExt;
use serde_json::json;
use std::fs;
use support::{client::AgentClient, *};

#[tokio::test]
async fn missing_and_legacy_library_defaults_do_not_change_legacy_sessions() {
    let profile = directory();
    let workspace = directory();
    let provider = FakeProvider::new(vec![]);
    let store = JsonConversationStore::open(profile.path()).await.unwrap();
    assert_eq!(
        store.load_library().await.unwrap().default_disabled_tools,
        ["shell"]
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
    legacy_library
        .as_object_mut()
        .unwrap()
        .remove("defaultDisabledTools");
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
    assert_eq!(
        manager
            .library_configuration()
            .unwrap()
            .default_disabled_tools,
        ["shell"]
    );
    let old = manager.get(&old_id).unwrap();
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
    for defaults in [
        json!(["edit_file"]),
        json!(["create_illustration", "delegate", "unavailable"]),
        json!([]),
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
                Some(json!({"defaultDisabledTools":defaults})),
            )
            .await
            .unwrap();
        assert_eq!(updated["defaultDisabledTools"], defaults);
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
        service.close().await.unwrap();
        let saved: serde_json::Value = serde_json::from_slice(
            &fs::read(profile.path().join("conversations/library.json")).unwrap(),
        )
        .unwrap();
        assert_eq!(saved["defaultDisabledTools"], defaults);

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
        let override_selection: ConversationSnapshot = serde_json::from_value(
            client
                .call(
                    "POST",
                    "/v1/conversations",
                    Some(json!({
                        "model":"fake", "workspace":workspace.path(), "disabledTools":[]
                    })),
                )
                .await
                .unwrap(),
        )
        .unwrap();
        assert!(override_selection.metadata.disabled_tools.is_empty());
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

// Deliberately request the bundled writers and previews even though none was offered.
const LEGACY_DENIED: &[&str] = &[
    "create_illustration",
    "edit_file",
    "inspect_file",
    "show_file",
];
fn unsolicited_calls(phase: &str) -> Script {
    let mut events = Vec::new();
    for &name in LEGACY_DENIED {
        events.push(ProviderEvent::ToolCall(ToolCall {
            name: name.into(),
            id: format!("{phase}-{name}"),
            arguments: Default::default(),
        }));
    }
    events.push(ProviderEvent::Done);
    response(events)
}

async fn assert_calls_denied(client: &AgentClient, id: &str, phase: &str) {
    // Subscribe before submitting: GET can show the terminal checkpoint while the
    // conversation is still busy. The terminal operation event follows idle release.
    let mut events = client.events(id, Default::default());
    events.next().await.unwrap().unwrap();
    let operation = client.submit(id, "preview").await.unwrap();
    let snapshot = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        loop {
            if let ServiceEvent::Runtime {
                event,
                snapshot: Some(snapshot),
            } = events.next().await.unwrap().unwrap()
                && event.operation_id == operation
                && matches!(event.kind, EventKind::Operation { state } if !state.active())
            {
                return snapshot;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(snapshot.operation.unwrap().state, OperationState::Completed);
    for &name in LEGACY_DENIED {
        let id = format!("{phase}-{name}");
        assert!(
            snapshot.messages.iter().any(|m| matches!(m,
            Message::Tool { call_id, outcome: ToolOutcome::NotExecuted, text, .. }
                if call_id == &id && text.contains("disabled for this session"))),
            "{id}"
        );
    }
}

#[tokio::test]
async fn bundled_catalog_migrates_saved_defaults_and_old_client_selections() {
    let profile = directory();
    let workspace = directory();
    let records = profile.path().join("conversations");
    let store = JsonConversationStore::open(&records).await.unwrap();
    let defaults = LibraryConfiguration {
        automatic_titles: false,
        default_disabled_tools: vec![
            "unavailable".into(),
            "show_visual".into(),
            "read_html".into(),
        ],
        ..Default::default()
    };
    store.save_library(defaults.clone()).await.unwrap();
    store.close().await.unwrap();

    let scripts = ["defaults", "create", "fork", "patch"]
        .into_iter()
        .flat_map(|phase| [unsolicited_calls(phase), answer()])
        .collect();
    let service = start_persistent_service(
        profile.path(),
        FakeProvider::new(scripts),
        false,
        "127.0.0.1:0".parse().unwrap(),
        http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let expected_defaults = [
        "create_illustration",
        "edit_file",
        "read_file",
        "show_file",
        "unavailable",
    ];
    assert_eq!(
        client.library().await.unwrap().default_disabled_tools,
        expected_defaults
    );
    let saved: LibraryConfiguration =
        serde_json::from_slice(&fs::read(records.join("library.json")).unwrap()).unwrap();
    assert_eq!(saved.default_disabled_tools, expected_defaults);
    let inherited = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    assert_eq!(inherited.metadata.disabled_tools, expected_defaults);
    assert_calls_denied(&client, &inherited.id, "defaults").await;
    assert_eq!(
        client
            .update_library(defaults)
            .await
            .unwrap()
            .default_disabled_tools,
        expected_defaults
    );

    // A client may supply either spelling or both. The two preview tools must
    // never require two entries, even if an old client supplies both denies.
    let explicit = json!([
        "write_html",
        "read_html",
        "read_file",
        "inspect_html",
        "show_html",
        "delegate"
    ]);
    let expected = json!([
        "create_illustration",
        "delegate",
        "edit_file",
        "read_file",
        "show_file"
    ]);
    let patched = client
        .call(
            "PATCH",
            "/v1/library",
            Some(json!({"defaultDisabledTools": explicit})),
        )
        .await
        .unwrap();
    assert_eq!(patched["defaultDisabledTools"], expected);
    let route = format!("/v1/conversations/{}", inherited.id);
    for (phase, method, path, preview) in [
        (
            "create",
            "POST",
            "/v1/conversations".to_owned(),
            "show_html",
        ),
        ("fork", "POST", format!("{route}/fork"), "inspect_file"),
        ("patch", "PATCH", route.clone(), "inspect_html"),
    ] {
        let mut body = json!({"disabledTools":["delegate", "read_html", "write_html", preview]});
        if phase == "create" {
            body["model"] = json!("fake");
            body["workspace"] = json!(workspace.path());
        }
        let updated = client.call(method, &path, Some(body)).await.unwrap();
        assert_eq!(updated["metadata"]["disabledTools"], expected);
        assert_calls_denied(&client, updated["id"].as_str().unwrap(), phase).await;
    }
    assert_eq!(
        client
            .call(
                "PATCH",
                &route,
                Some(json!({"disabledTools":["show_visual", "unknown"]}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    service.close().await.unwrap();

    let store = JsonConversationStore::open(&records).await.unwrap();
    assert_eq!(
        json!(store.load_library().await.unwrap().default_disabled_tools),
        expected
    );
    for record in store.load().await.unwrap() {
        assert_eq!(json!(record.metadata.disabled_tools), expected);
    }
    store.close().await.unwrap();
}

#[tokio::test]
async fn library_patch_rejects_invalid_disabled_tools_without_changing_defaults() {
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
        assert_eq!(client.library().await.unwrap(), original);
    }
    // A formerly full policy must still fit after write_html takes two slots,
    // without relaxing the limit for another unrelated name.
    let mut full: Vec<String> = (0..255).map(|i| format!("tool{i}")).collect();
    full.push("write_html".into());
    let saved = client
        .call(
            "PATCH",
            "/v1/library",
            Some(json!({"defaultDisabledTools":full})),
        )
        .await
        .unwrap();
    full.pop();
    full.extend(["edit_file".into(), "create_illustration".into()]);
    full.sort_unstable();
    assert_eq!(saved["defaultDisabledTools"], json!(full));
    full.push("one_too_many".into());
    assert_eq!(
        client
            .call(
                "PATCH",
                "/v1/library",
                Some(json!({"defaultDisabledTools":full}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    service.close().await.unwrap();
}
