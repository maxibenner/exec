mod support;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use exec_agent::{
    Error,
    core::ChatProvider,
    manager::AgentManager,
    providers::{
        DeepSeekProvider, ProviderRegistry, credential_store::DeepSeekCredentials,
        openai::OpenAIProvider,
    },
    service::{Service, ServiceOptions, start_service},
};
use serde_json::{Value, json};
use std::{fs, os::unix::fs::PermissionsExt, path::Path, sync::Arc};
use support::client::AgentClient;

async fn open_registry(path: &Path) -> Arc<ProviderRegistry> {
    let deepseek = Arc::new(
        DeepSeekProvider::managed(DeepSeekCredentials::open(path.into(), None).await.unwrap())
            .unwrap(),
    );
    let openai = Arc::new(OpenAIProvider::configured(path.into(), None).await.unwrap());
    Arc::new(
        ProviderRegistry::new(
            "deepseek",
            vec![("deepseek".into(), deepseek), ("openai".into(), openai)],
        )
        .unwrap()
        .with_accounts(path.into())
        .await
        .unwrap(),
    )
}

async fn open_service(registry: Arc<ProviderRegistry>) -> (Service, AgentClient) {
    let service = start_service(ServiceOptions {
        access: support::http_access(),
        manager: Arc::new(AgentManager::default()),
        provider: registry,
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    (service, client)
}

fn find<'a>(list: &'a Value, id: &str) -> &'a Value {
    list.as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == id)
        .unwrap()
}

fn private_root() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700)).unwrap();
    dir
}

#[tokio::test]
async fn deepseek_named_adds_are_independent_and_rename_survives_reconnect_and_restart() {
    let root = private_root();
    let path = root.path().join("credentials.json");
    let registry = open_registry(&path).await;
    let (service, client) = open_service(registry.clone()).await;
    let base = "/v1/providers/deepseek";
    let default = client
        .call("PUT", base, Some(json!({"apiKey":"default-test-key"})))
        .await
        .unwrap();
    assert_eq!(find(&default, "deepseek")["connected"], true);

    for _ in 0..2 {
        client
            .call(
                "PUT",
                base,
                Some(json!({"apiKey":"duplicate-test-key", "display_name":"Work"})),
            )
            .await
            .unwrap();
    }
    let list = client.call("GET", "/v1/providers", None).await.unwrap();
    let ids: Vec<_> = list
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["name"] == "Work")
        .map(|row| row["id"].as_str().unwrap())
        .collect();
    assert_eq!(ids.len(), 2);
    let (first, second) = (ids[0], ids[1]);
    assert_ne!(first, second);
    assert!(first.starts_with("deepseek-") && second.starts_with("deepseek-"));
    assert_eq!(
        registry
            .provider_id(&format!("{first}/deepseek-chat"))
            .as_deref(),
        Some(first)
    );
    assert_eq!(
        registry.provider_id("deepseek-chat").as_deref(),
        Some("deepseek")
    );
    assert!(!list.to_string().contains("test-key"));

    let target = format!("/v1/providers/{first}");
    let identity = registry.metadata_identity(first).unwrap();
    let renamed = client
        .call("PATCH", &target, Some(json!({"display_name":" Research "})))
        .await
        .unwrap();
    assert_eq!(find(&renamed, first)["name"], "Research");
    assert_eq!(find(&renamed, second)["name"], "Work");
    assert_eq!(
        registry.metadata_identity(first).as_deref(),
        Some(identity.as_str())
    );
    for (method, url, body) in [
        (
            "PUT",
            base,
            json!({"apiKey":"must-not-write", "display_name":null}),
        ),
        (
            "PUT",
            &target,
            json!({"apiKey":"must-not-write", "display_name":"another"}),
        ),
        ("PATCH", &target, json!({"display_name":" "})),
        ("PATCH", &target, json!({"display_name":"bad\nname"})),
    ] {
        assert!(matches!(
            client.call(method, url, Some(body)).await,
            Err(Error::Api(400))
        ));
    }
    let reconnected = client
        .call(
            "PUT",
            &target,
            Some(json!({"apiKey":"replacement-test-key"})),
        )
        .await
        .unwrap();
    assert_eq!(find(&reconnected, first)["name"], "Research");
    assert_eq!(
        registry.metadata_identity(second).as_deref(),
        Some(identity.as_str())
    );
    assert_ne!(registry.metadata_identity(first).unwrap(), identity);
    assert_eq!(reconnected.as_array().unwrap().len(), 4);
    service.close().await.unwrap();

    let registry = open_registry(&path).await;
    let (service, client) = open_service(registry.clone()).await;
    let list = client.call("GET", "/v1/providers", None).await.unwrap();
    assert_eq!(find(&list, first)["name"], "Research");
    assert_eq!(find(&list, second)["name"], "Work");
    let list = client.call("DELETE", &target, None).await.unwrap();
    assert!(
        !list
            .as_array()
            .unwrap()
            .iter()
            .any(|row| row["id"] == first)
    );
    assert_eq!(find(&list, second)["connected"], true);
    assert_eq!(find(&list, "deepseek")["connected"], true);
    assert_eq!(
        registry.provider_id(&format!("{first}/deepseek-chat")),
        None
    );
    assert!(matches!(
        client
            .call("PATCH", &target, Some(json!({"display_name":"Missing"})))
            .await,
        Err(Error::Api(404))
    ));

    client
        .call("PATCH", base, Some(json!({"display_name":"Default label"})))
        .await
        .unwrap();
    let list = client.call("DELETE", base, None).await.unwrap();
    assert_eq!(find(&list, "deepseek")["connected"], false);
    assert_eq!(find(&list, "deepseek")["name"], "Default label");
    service.close().await.unwrap();
    let reloaded = open_registry(&path).await;
    assert!(!reloaded.connections().iter().any(|row| row.id == first));
    assert!(
        reloaded
            .connections()
            .iter()
            .any(|row| row.id == "deepseek" && row.name == "Default label" && !row.connected)
    );
}

#[tokio::test]
async fn openai_account_slots_load_separate_identities_and_keep_the_original_image_route() {
    let root = private_root();
    let path = root.path().join("credentials.json");
    let session = |account: &str, name: &str| {
        let payload = URL_SAFE_NO_PAD.encode(
            json!({"https://api.openai.com/auth":{"chatgpt_account_id":account}}).to_string(),
        );
        json!({"accessToken":format!("x.{payload}.y"),"refreshToken":"test-token","accountId":account,"subject":account,"expiresAt":4000000000_u64,"displayName":name})
    };
    let extra = "openai-aaaaaaaaaaaaaaaaaaaaaaa";
    let document =
        json!({"openai":session("first", "Original"), (extra):session("second", "Other")});
    fs::write(&path, document.to_string()).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
    let registry = open_registry(&path).await;
    assert_eq!(
        registry.image_generation_provider_id().as_deref(),
        Some("openai")
    );
    assert_eq!(
        registry
            .provider_id(&format!("{extra}/gpt-test"))
            .as_deref(),
        Some(extra)
    );
    assert_ne!(
        registry.metadata_identity("openai").unwrap(),
        registry.metadata_identity(extra).unwrap()
    );
    registry
        .rename_account(extra, "Renamed".into())
        .await
        .unwrap();
    let reloaded = open_registry(&path).await;
    assert!(
        reloaded
            .connections()
            .iter()
            .any(|row| row.id == extra && row.name == "Renamed" && row.connected)
    );
    let stored: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert_eq!(stored["openai"], document["openai"]);
    assert_eq!(stored[extra]["accessToken"], document[extra]["accessToken"]);
}
