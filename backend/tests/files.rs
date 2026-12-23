use std::path::Path;
#[path = "files/consent.rs"]
mod consent;
#[path = "files/replay.rs"]
mod replay;
mod support;
use base64::{Engine, engine::general_purpose::STANDARD as B64};
use exec_agent::{core::*, service::*};
use serde_json::json;
use std::{os::unix::fs::PermissionsExt, time::Duration};
use support::{FakeProvider, client::AgentClient};
use tokio_util::sync::CancellationToken;

async fn upload(client: &AgentClient, id: &str, name: &str, bytes: &[u8]) -> FileRef {
    serde_json::from_value(
        client
            .call(
                "POST",
                &format!("/v1/conversations/{id}/files"),
                Some(json!({"name":name,"base64":B64.encode(bytes)})),
            )
            .await
            .unwrap(),
    )
    .unwrap()
}
async fn terminal(client: &AgentClient, id: &str) -> ConversationSnapshot {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let snapshot: ConversationSnapshot = serde_json::from_value(
                client
                    .call("GET", &format!("/v1/conversations/{id}"), None)
                    .await
                    .unwrap(),
            )
            .unwrap();
            if snapshot
                .operation
                .as_ref()
                .is_some_and(|o| !o.state.active())
            {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn streamed_file_exceeds_inline_limit_but_stays_private_and_owned() {
    use bytes::Bytes;
    use sha2::{Digest, Sha256};

    let profile = support::directory();
    let workspace = support::directory();
    let service = start_persistent_service(
        profile.path(),
        FakeProvider::new(vec![support::answer()]),
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let path = workspace.path().to_str().unwrap();
    let owner = client.create("fake", path).await.unwrap();
    let other = client.create("fake", path).await.unwrap();
    let http = reqwest::Client::builder().no_proxy().build().unwrap();
    let post = |query: &str| {
        http.post(format!(
            "http://{}/v1/conversations/{}/files?{query}",
            service.address, owner.id
        ))
        .header("Content-Type", "application/octet-stream")
    };
    let query = "name=caf%C3%A9%20%2B%26%25.txt";
    assert_eq!(post(query).send().await.unwrap().status(), 401);
    for invalid in [
        "name=..%2Fclip.mp4",
        "name=%FF.mp4",
        "name=x%XX.mp4",
        "name=x.mp4&name=y.mp4",
    ] {
        assert!(
            post(invalid)
                .bearer_auth(support::API_TOKEN)
                .send()
                .await
                .unwrap()
                .status()
                .is_client_error()
        );
    }
    let block = Bytes::from(vec![0xA5; 1024 * 1024]);
    let count = 100;
    let mut hash = Sha256::new();
    for _ in 0..count {
        hash.update(&block);
    }
    let stream =
        futures_util::stream::iter((0..count).map(move |_| Ok::<_, std::io::Error>(block.clone())));
    let response = post(query)
        .bearer_auth(support::API_TOKEN)
        .body(reqwest::Body::wrap_stream(stream))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 201);
    let file: FileRef = response.json().await.unwrap();
    assert_eq!(file.name, "café +&%.txt");
    assert_eq!(file.byte_count, count * 1024 * 1024);
    assert_eq!(file.sha256, format!("{:x}", hash.finalize()));
    let meta = std::fs::metadata(
        profile
            .path()
            .join("sessions")
            .join(&owner.id)
            .join(file.path.strip_prefix("$SESSION/").unwrap()),
    )
    .unwrap();
    assert_eq!(meta.len(), file.byte_count as u64);
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    for id in [&other.id, &owner.id] {
        let result = client
            .call(
                "POST",
                &format!("/v1/conversations/{id}/turns"),
                Some(json!({"text":"", "files":[file.id]})),
            )
            .await;
        assert_eq!(result.is_ok(), id == &owner.id);
    }
    let snapshot = terminal(&client, &owner.id).await;
    assert!(matches!(&snapshot.messages[0], Message::User { files, .. } if files == &[file]));
    service.close().await.unwrap();
}

#[tokio::test]
async fn queued_file_only_input_survives_cancellation_and_restart_without_replay() {
    let profile = support::directory();
    let workspace = support::directory();
    let entered = CancellationToken::new();
    let provider = FakeProvider::new(vec![support::waiting(entered.clone())]);
    let service = start_persistent_service(
        profile.path(),
        provider.clone(),
        true,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let op = client.submit(&c.id, "hold").await.unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    let file = upload(&client, &c.id, "notes.md", b"queued notes").await;
    let route = format!("/v1/conversations/{}/steer", c.id);
    assert!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"operationID":new_id(),"text":"","files":[file.id]}))
            )
            .await
            .is_err()
    );
    assert!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"operationID":op,"text":" ".repeat(128 * 1024 + 1),"files":[file.id]}))
            )
            .await
            .is_err()
    );
    client
        .call(
            "POST",
            &route,
            Some(json!({"operationID":op,"text":"","files":[file.id]})),
        )
        .await
        .unwrap();
    client
        .call(
            "POST",
            &format!("/v1/conversations/{}/cancel", c.id),
            Some(json!({"operationID":op})),
        )
        .await
        .unwrap();
    let snapshot = terminal(&client, &c.id).await;
    assert!(
        matches!(&snapshot.pending_input[..], [Message::User { files, text, .. }] if files == std::slice::from_ref(&file) && text.is_empty())
    );
    assert!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"operationID":op,"text":"","files":[file.id]}))
            )
            .await
            .is_err()
    );
    service.close().await.unwrap();
    let service = start_persistent_service(
        profile.path(),
        provider.clone(),
        true,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let snapshot = client
        .call("GET", &format!("/v1/conversations/{}", c.id), None)
        .await
        .unwrap();
    assert_eq!(snapshot["pendingInput"][0]["files"][0]["id"], file.id);
    assert_eq!(provider.count(), 1);
    client.delete(&c.id).await.unwrap();
    assert!(!profile.path().join("sessions").join(&c.id).exists());
    service.close().await.unwrap();
}

#[tokio::test]
async fn session_tree_survives_fork_relocation_and_independent_deletion() {
    let profile = support::directory();
    let original = profile.path().join("original");
    let moved = profile.path().join("moved");
    let workspace = support::directory();
    let start = |path: std::path::PathBuf| async move {
        start_persistent_service(
            &path,
            FakeProvider::new(vec![support::answer()]),
            true,
            "127.0.0.1:0".parse().unwrap(),
            support::http_access(),
        )
        .await
        .unwrap()
    };
    let service = start(original.clone()).await;
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let owner = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let mut ids = Vec::new();
    for i in 0..5 {
        let file = upload(&client, &owner.id, "brief.txt", &[i]).await;
        ids.push(file.id);
    }
    client
        .call(
            "POST",
            &format!("/v1/conversations/{}/turns", owner.id),
            Some(json!({"text":"read these", "files":ids})),
        )
        .await
        .unwrap();
    let snapshot = terminal(&client, &owner.id).await;
    assert!(matches!(&snapshot.messages[0], Message::User {files, ..} if files.len()==5));
    let root = original.join("sessions").join(&owner.id);
    std::fs::create_dir_all(root.join("deck/empty")).unwrap();
    std::fs::write(root.join("deck/slides.js"), b"source").unwrap();
    std::fs::write(workspace.path().join("external"), b"untouched").unwrap();
    std::os::unix::fs::symlink(workspace.path(), root.join("outside")).unwrap();
    let fork = client.fork(&owner.id).await.unwrap();
    std::fs::write(root.join("deck/slides.js"), b"changed").unwrap();
    service.close().await.unwrap();
    std::fs::rename(original, &moved).unwrap();
    let service = start(moved.clone()).await;
    let client = AgentClient::new(service.address).unwrap();
    client.get(&fork.id).await.unwrap();
    client.delete(&owner.id).await.unwrap();
    assert!(!moved.join("sessions").join(&owner.id).exists());
    let copy = moved.join("sessions").join(&fork.id);
    assert!(copy.join("deck/empty").is_dir());
    assert_eq!(
        std::fs::read(copy.join("deck/slides.js")).unwrap(),
        b"source"
    );
    assert_eq!(
        std::fs::read(copy.join("inputs/brief (5).txt")).unwrap(),
        [4]
    );
    client.delete(&fork.id).await.unwrap();
    assert!(!copy.exists());
    assert_eq!(
        std::fs::read(workspace.path().join("external")).unwrap(),
        b"untouched"
    );
    service.close().await.unwrap();
}

#[tokio::test]
async fn inline_styles_are_seeded_once_and_follow_session_files() {
    let profile = support::directory();
    let provider = FakeProvider::new(vec![support::answer(), support::answer()]);
    let start = || {
        start_persistent_service(
            profile.path(),
            provider.clone(),
            false,
            "127.0.0.1:0".parse().unwrap(),
            support::http_access(),
        )
    };
    let service = start().await.unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let owner: ConversationSnapshot = serde_json::from_value(
        client
            .call(
                "POST",
                "/v1/conversations",
                Some(json!({"model":"fake","workspace":null})),
            )
            .await
            .unwrap(),
    )
    .unwrap();
    let css = |id: &str| profile.path().join("sessions").join(id).join("exec.css");
    let path = css(&owner.id);
    assert_eq!(
        std::fs::read_to_string(&path).unwrap(),
        include_str!("../src/exec.css")
    );
    assert_eq!(
        std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    client.submit(&owner.id, "Draw a chart").await.unwrap();
    terminal(&client, &owner.id).await;
    let prompt = provider.requests.lock().unwrap()[0].instructions.clone();
    assert!(prompt.contains("$SESSION/exec.css") && prompt.contains(r#"href="./exec.css""#));
    std::fs::write(&path, "body { color: red }").unwrap();
    let fork = client.fork(&owner.id).await.unwrap();
    std::fs::remove_file(&path).unwrap();
    service.close().await.unwrap();
    let service = start().await.unwrap();
    assert_eq!(
        std::fs::read_to_string(css(&fork.id)).unwrap(),
        "body { color: red }"
    );
    assert!(!path.exists());
    let client = AgentClient::new(service.address).unwrap();
    client.submit(&owner.id, "Hello").await.unwrap();
    terminal(&client, &owner.id).await;
    assert!(
        !provider.requests.lock().unwrap()[1]
            .instructions
            .contains("exec.css")
    );
    service.close().await.unwrap();
}
