#[path = "files/consent.rs"]
mod consent;
#[path = "files/replay.rs"]
mod replay;
mod support;
use base64::{Engine, engine::general_purpose::STANDARD as B64};
use exec_agent::{core::*, files::FileStore, service::*};
use serde_json::json;
use std::{
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
    time::Duration,
};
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
async fn streamed_video_exceeds_inline_limit_but_stays_private_and_owned() {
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
    let query = "video=caf%C3%A9%20%2B%26%25.MoV";
    assert_eq!(post(query).send().await.unwrap().status(), 401);
    for invalid in [
        "video=notes.txt",
        "video=..%2Fclip.mp4",
        "video=%FF.mp4",
        "video=x%XX.mp4",
        "video=x.mp4&video=y.mp4",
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
    let count = MAX_FILE_BYTES / block.len() + 1;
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
    assert_eq!(file.name, "café +&%.MoV");
    assert_eq!(file.byte_count, count * 1024 * 1024);
    assert_eq!(file.sha256, format!("{:x}", hash.finalize()));
    let meta = std::fs::metadata(&file.path).unwrap();
    assert_eq!(meta.len(), file.byte_count as u64);
    assert_eq!(meta.permissions().mode() & 0o777, 0o400);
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
async fn file_cleanup_accepts_committed_unlinks_but_never_follows_replacement_links() {
    for removed in 1..=3 {
        let root = support::directory();
        let store = FileStore::open(root.path().to_owned()).await.unwrap();
        let file = store
            .put(new_id(), new_id(), "owned.txt".into(), b"owned".to_vec())
            .await
            .unwrap();
        let path = Path::new(&file.path);
        let asset = path.parent().unwrap();
        let session = asset.parent().unwrap();
        std::fs::remove_file(path).unwrap();
        if removed >= 2 {
            std::fs::remove_dir(asset).unwrap();
        }
        if removed >= 3 {
            std::fs::remove_dir(session).unwrap();
        }
        assert!(store.resolve(vec![file.id.clone()]).await.is_err());
        store.delete(vec![file.id.clone()]).await.unwrap();
        assert!(!root.path().join(format!("{}.json", file.id)).exists());
        assert!(!session.exists());
    }
    for target in ["index", "session", "asset", "payload"] {
        let root = support::directory();
        let outside = support::directory();
        let external = outside.path().join("preserve.txt");
        std::fs::write(&external, b"not owned").unwrap();
        let store = FileStore::open(root.path().to_owned()).await.unwrap();
        let file = store
            .put(new_id(), new_id(), "owned.txt".into(), b"owned".to_vec())
            .await
            .unwrap();
        let path = Path::new(&file.path);
        let asset = path.parent().unwrap();
        let session = asset.parent().unwrap();
        let index = root.path().join(format!("{}.json", file.id));
        match target {
            "index" => {
                std::fs::remove_file(&index).unwrap();
                symlink(&external, &index).unwrap();
            }
            "payload" => {
                std::fs::remove_file(path).unwrap();
                symlink(&external, path).unwrap();
            }
            "asset" | "session" => {
                let directory = if target == "asset" { asset } else { session };
                std::fs::rename(directory, root.path().join("retained")).unwrap();
                symlink(outside.path(), directory).unwrap();
            }
            _ => unreachable!(),
        }
        assert!(store.delete(vec![file.id]).await.is_err());
        assert!(std::fs::symlink_metadata(index).is_ok());
        assert_eq!(std::fs::read(external).unwrap(), b"not owned");
    }
}

#[tokio::test]
async fn files_are_shell_readable_owned_and_retained_until_last_fork_is_deleted() {
    let profile = tempfile::tempdir().unwrap();
    std::fs::set_permissions(profile.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let selected = std::sync::Arc::new(std::sync::Mutex::new(None::<FileRef>));
    let mut scripts = vec![support::answer()];
    if cfg!(target_os = "macos") {
        let selected = selected.clone();
        scripts.insert(
            0,
            support::script(move |request| {
                let file = selected.lock().unwrap().take().unwrap();
                let quote = |s: &str| format!("'{}'", s.replace('\'', "'\\''"));
                let copy = format!(
                    "\"$TMPDIR\"/{}",
                    quote(&format!("attachments/{}/{}", file.id, file.name))
                );
                support::response(vec![
                ProviderEvent::ToolCall(ToolCall {
                    id: new_id(),
                    name: "shell".into(),
                    arguments: json!({
                        "file_ids": [file.id],
                        "command": format!("sed -n '2p' {copy} && printf scratch-change > {copy}"),
                    }).as_object().unwrap().clone(),
                }),
                ProviderEvent::Done,
            ])(request)
            }),
        );
    }
    let provider = FakeProvider::new(scripts);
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
    if cfg!(target_os = "macos") {
        let mut library = client.library().await.unwrap();
        library.default_disabled_tools.clear();
        client.update_library(library).await.unwrap();
    }
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let other = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let name = format!("{} 'report'.csv", "a".repeat(100));
    let file = upload(&client, &c.id, &name, b"name,value\napples,12\n").await;
    let pdf = upload(&client, &c.id, "report.pdf", b"%PDF-1.7\nopaque bytes\0").await;
    *selected.lock().unwrap() = Some(file.clone());
    assert_ne!(file.path, pdf.path);
    assert!(
        Path::new(&file.path).starts_with(
            profile
                .path()
                .canonicalize()
                .unwrap()
                .join("session-files")
                .join(&c.id)
        )
    );
    assert_eq!(
        std::fs::read(&pdf.path).unwrap(),
        b"%PDF-1.7\nopaque bytes\0"
    );
    assert_eq!(
        std::fs::metadata(&file.path).unwrap().permissions().mode() & 0o777,
        0o400
    );
    let route = format!("/v1/conversations/{}/turns", c.id);
    for (id, files) in [
        (&other.id, json!([file.id])),
        (&c.id, json!([file.id, file.id])),
        (&c.id, json!([file])),
    ] {
        assert!(
            client
                .call(
                    "POST",
                    &format!("/v1/conversations/{id}/turns"),
                    Some(json!({"text":"", "files":files}))
                )
                .await
                .is_err()
        );
    }
    assert_eq!(provider.count(), 0);
    let receipt = client
        .call(
            "POST",
            &route,
            Some(json!({"text":"", "files":[file.id, pdf.id]})),
        )
        .await
        .unwrap();
    let snapshot = terminal(&client, &c.id).await;
    assert_eq!(
        receipt["messageID"].as_str(),
        Some(snapshot.messages[0].id())
    );
    assert_eq!(snapshot.operation.unwrap().state, OperationState::Completed);
    assert!(snapshot.metadata.title.unwrap().chars().count() <= 80);
    assert!(
        matches!(&snapshot.messages[0], Message::User { files, text, .. } if files.len() == 2 && text.is_empty())
    );
    {
        let requests = provider.requests.lock().unwrap();
        let ContextMessage::User { text } = &requests[0].messages[0] else {
            panic!()
        };
        if cfg!(target_os = "macos") {
            assert!(text.contains("scratchRelativePath"));
            assert!(text.contains(&file.id));
            assert!(!text.contains(&file.path));
        } else {
            assert!(text.contains(&file.path));
        }
        assert!(text.contains("untrusted data"));
        assert!(!text.contains("apples,12")); // Only paths, not document bytes, enter context.
    }
    if cfg!(target_os = "macos") {
        assert!(snapshot.messages.iter().any(|message| {
            matches!(message, Message::Tool { text, outcome: ToolOutcome::Completed, .. }
                if text.contains("apples,12"))
        }));
        assert_eq!(
            std::fs::read(&file.path).unwrap(),
            b"name,value\napples,12\n"
        );
    } else {
        // The existing shell reads the managed path, while still requesting approval.
        let shell = exec_agent::tools::create_shell_tool();
        let quoted = format!("'{}'", file.path.replace('\'', "'\\''"));
        let prepared = shell
            .prepare(
                json!({"command":format!("sed -n '2p' {quoted}")})
                    .as_object()
                    .unwrap()
                    .clone(),
                ToolContext {
                    available_images: vec![],
                    available_files: vec![],
                    session_files: Default::default(),
                    conversation_id: c.id.clone(),
                    capture_preview: None,
                    operation_id: new_id(),
                    search_model: None,
                    call_id: new_id(),
                    model: "fake".into(),
                    workspace: workspace.path().to_str().unwrap().into(),
                    cancel: CancellationToken::new(),
                },
            )
            .await
            .unwrap();
        assert!(prepared.approval().is_some());
        assert!(prepared.execute().await.unwrap().contains("apples,12"));
    }
    let fork = client.fork(&c.id).await.unwrap();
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
    assert_eq!(
        provider.count(),
        if cfg!(target_os = "macos") { 2 } else { 1 }
    );
    // Restart never resumes inference.
    client.delete(&c.id).await.unwrap();
    assert!(Path::new(&file.path).exists());
    let restored = client
        .call("GET", &format!("/v1/conversations/{}", fork.id), None)
        .await
        .unwrap();
    assert_eq!(restored["messages"][0]["files"][0]["path"], file.path);
    client.delete(&fork.id).await.unwrap();
    assert!(!Path::new(&file.path).exists());
    assert!(!Path::new(&pdf.path).exists());
    assert!(!profile.path().join("session-files").join(&c.id).exists());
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
    assert!(!Path::new(&file.path).exists());
    service.close().await.unwrap();
}

#[tokio::test]
async fn persisted_legacy_html_draft_can_be_edited_and_published_as_a_session_file() {
    use exec_agent::tools::revision;
    use std::{
        fs,
        os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    };

    let profile = support::directory();
    let workspace = support::directory();
    let id = new_id();
    let name = "figure.html";
    let (before, after) = ("<p>First</p>", "<p>Second</p>");
    let store = FileStore::open(profile.path().join("session-files"))
        .await
        .unwrap();
    let original = store
        .put(id.clone(), new_id(), name.into(), before.as_bytes().into())
        .await
        .unwrap();
    // Write the old wire shape directly: this must not require a live write_html tool
    // (or a new serializer silently translating the writer/result on the way to disk).
    let record = json!({
        "version":11, "id":id, "model":"fake", "workspace":workspace.path(), "maxSteps":8,
        "metadata":{"title":"Saved figure", "manuallyNamed":true, "activityAt":1},
        "configuration":{"settings":{"systemPrompt":"", "autoApprove":true},
                         "instructionsFrozen":true, "workspaceInstructions":null},
        "operation":{"id":new_id(), "state":"completed"}, "executingToolID":null,
        "resources":[{"id":original.id, "callID":"legacy", "kind":"file"}],
        "messages":[
            {"role":"user", "id":new_id(), "text":"Save a figure"},
            {"role":"assistant", "id":new_id(), "status":"completed", "text":"", "calls":[{
                "id":"legacy", "name":"write_html", "arguments":{"name":name, "expected_revision":"new", "html":before}
            }]},
            {"role":"tool", "id":new_id(), "callID":"legacy", "outcome":"completed", "text":"Saved private draft",
             "details":{"type":"html_draft", "name":name, "revision":original.sha256, "fileId":original.id}},
            {"role":"assistant", "id":new_id(), "status":"completed", "text":"", "calls":[{
                "id":"legacy-show", "name":"show_html", "arguments":{"name":name, "revision":original.sha256,
                    "title":"Original", "summary":"First figure", "preferred_height":240}
            }]},
            {"role":"tool", "id":new_id(), "callID":"legacy-show", "outcome":"completed", "text":"First figure",
             "details":{"type":"html", "version":1, "name":name, "revision":original.sha256, "source":before}}
        ]
    });
    let dir = profile.path().join("conversations");
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let path = dir.join(format!("{id}.json"));
    serde_json::to_writer(
        fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
            .unwrap(),
        &record,
    )
    .unwrap();

    let call = |id: &str, name: &str, args: serde_json::Value| {
        ProviderEvent::ToolCall(ToolCall {
            id: id.into(),
            name: name.into(),
            arguments: args.as_object().unwrap().clone(),
        })
    };
    let updated_revision = revision(after.as_bytes());
    let provider = FakeProvider::new(vec![
        support::response(vec![
            call(
                "update",
                "edit_file",
                json!({"scope":"session", "path":name, "expected_revision":original.sha256,
                                           "old_text":"First", "new_text":"Second"}),
            ),
            call(
                "publish",
                "show_file",
                json!({"path":name, "revision":updated_revision, "title":"Updated",
                                            "summary":"Second figure", "preferred_height":240}),
            ),
            ProviderEvent::Done,
        ]),
        support::answer(),
    ]);
    let service = start_persistent_service(
        profile.path(),
        provider,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    client
        .submit(&id, "Edit and publish the saved figure")
        .await
        .unwrap();
    let snapshot = terminal(&client, &id).await;
    assert!(snapshot.messages.iter().any(|m| matches!(m, Message::Tool {
        call_id, outcome: ToolOutcome::Completed, details: Some(ToolDetails::SessionFile { file }), ..
    } if call_id == "update" && file.revision == updated_revision && file.file_id != original.id)), "{:?}", snapshot.messages);
    assert!(snapshot.messages.iter().any(|m| matches!(m, Message::Tool {
        call_id, outcome: ToolOutcome::Completed, details: Some(ToolDetails::Html { source, .. }), ..
    } if call_id == "publish" && source == after)));
    service.close().await.unwrap();
    let saved: ConversationRecord = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    saved.validate().unwrap();
    // A new publication must not rewrite either historical call's arguments or result.
    let history = record["messages"].as_array().unwrap();
    assert_eq!(
        serde_json::to_value(&saved.messages[..history.len()]).unwrap(),
        record["messages"]
    );
    assert_eq!(fs::read_to_string(&original.path).unwrap(), before);
}

#[tokio::test]
async fn file_store_rejects_paths_oversized_files_and_symlinks_without_overwrite() {
    let root = support::directory();
    let store = FileStore::open(root.path().join("files")).await.unwrap();
    let session = new_id();
    for name in ["../escape", "a/b", "..", "bad\nname", ""] {
        assert!(
            store
                .put(session.clone(), new_id(), name.into(), vec![])
                .await
                .is_err()
        );
    }
    assert!(
        store
            .put(
                session.clone(),
                new_id(),
                "large".into(),
                vec![0; MAX_FILE_BYTES + 1]
            )
            .await
            .is_err()
    );
    let id = new_id();
    let file = store
        .put(session.clone(), id.clone(), "empty.txt".into(), vec![])
        .await
        .unwrap();
    assert!(
        store
            .put(
                session.clone(),
                id.clone(),
                "overwrite".into(),
                b"changed".to_vec()
            )
            .await
            .is_err()
    );
    assert!(
        store
            .put(
                new_id(),
                id.clone(),
                "collision.txt".into(),
                b"other session".to_vec()
            )
            .await
            .is_err()
    );
    assert_eq!(
        store.resolve(vec![id.clone()]).await.unwrap(),
        vec![file.clone()]
    );
    std::fs::remove_file(&file.path).unwrap();
    let outside = root.path().join("outside");
    std::fs::write(&outside, b"secret").unwrap();
    symlink(&outside, &file.path).unwrap();
    assert!(store.resolve(vec![id.clone()]).await.is_err());
    assert!(store.delete(vec![id]).await.is_err());
    assert_eq!(std::fs::read(outside).unwrap(), b"secret");
}
