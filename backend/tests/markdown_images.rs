mod support;

use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::STANDARD};
use exec_agent::{
    Error, Result,
    core::*,
    images::ImageStore,
    service::start_persistent_service,
    storage::{ConversationStore, JsonConversationStore},
};
use futures_util::stream::BoxStream;
use serde_json::json;
use std::{
    ffi::CString,
    fs,
    io::Cursor,
    os::unix::fs::{MetadataExt, symlink},
    sync::Arc,
    time::Duration,
};
use support::{FakeProvider, client::AgentClient};
use tokio_util::sync::CancellationToken;

fn fixture(format: image::ImageFormat) -> Vec<u8> {
    let mut bytes = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 3)
        .write_to(&mut bytes, format)
        .unwrap();
    bytes.into_inner()
}

#[tokio::test]
async fn local_images_load_decoded_paths_without_mutating_the_conversation_or_importing() {
    let profile = support::directory();
    let workspace = support::directory();
    let provider = FakeProvider::new(vec![]);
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
    let c = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let route = format!("/v1/conversations/{}/markdown-image", c.id);
    let record = profile
        .path()
        .join("conversations")
        .join(format!("{}.json", c.id));
    let before = fs::read(&record).unwrap();
    fs::create_dir(workspace.path().join("figures")).unwrap();
    for (name, format) in [
        ("figures/plot final.png", image::ImageFormat::Png),
        ("photo %20.jpg", image::ImageFormat::Jpeg),
    ] {
        let bytes = fixture(format);
        fs::write(workspace.path().join(name), &bytes).unwrap();
        assert_eq!(
            client
                .call("POST", &route, Some(json!({"source":name})))
                .await
                .unwrap(),
            json!({"base64": STANDARD.encode(bytes)})
        );
    }
    let file = workspace.path().join("figures/plot final.png");
    let elsewhere = tempfile::tempdir().unwrap();
    let outside = elsewhere.path().join("outside.png");
    fs::copy(&file, &outside).unwrap();
    symlink(&outside, workspace.path().join("link.png")).unwrap();
    symlink(elsewhere.path(), workspace.path().join("link-dir")).unwrap();
    fs::write(workspace.path().join("invalid.png"), b"not an image").unwrap();
    fs::File::create(workspace.path().join("oversized.png"))
        .unwrap()
        .set_len(8 * 1024 * 1024 + 1)
        .unwrap();
    let fifo = CString::new(workspace.path().join("pipe").to_str().unwrap()).unwrap();
    // SAFETY: fifo is NUL-terminated and lives for the call.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    for source in [
        file.to_str().unwrap(),
        outside.to_str().unwrap(),
        "../outside.png",
        "figures/../invalid.png",
        "link.png",
        "link-dir/outside.png",
        "pipe",
        "oversized.png",
        "invalid.png",
        "figures/plot%20final.png",
        "http://example.com/plot.png",
        "https://127.0.0.1/plot.png",
    ] {
        let result = tokio::time::timeout(
            Duration::from_secs(3),
            client.call("POST", &route, Some(json!({"source":source}))),
        )
        .await
        .unwrap();
        assert_eq!(result, Err(Error::Api(400)), "{source}");
    }
    assert_eq!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"source":"ignored", "other":true}))
            )
            .await,
        Err(Error::Api(400))
    );
    assert_eq!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"source":"x".repeat(32 * 1024)}))
            )
            .await,
        Err(Error::Api(413))
    );
    assert_eq!(
        client
            .call(
                "POST",
                &format!("/v1/conversations/{}/markdown-image", new_id()),
                Some(json!({"source":"invalid.png"}))
            )
            .await,
        Err(Error::Api(404))
    );
    assert_eq!(client.get(&c.id).await.unwrap(), c);
    assert_eq!(fs::read(&record).unwrap(), before);
    assert_eq!(
        fs::read_dir(profile.path().join("images")).unwrap().count(),
        0
    );
    assert_eq!(provider.count(), 0);
    service.close().await.unwrap();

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
    assert_eq!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"source":"figures/plot final.png"}))
            )
            .await,
        Err(Error::Api(400))
    );
    service.close().await.unwrap();
}

#[tokio::test]
async fn deleting_chat_preserves_rendered_workspace_png_but_removes_uploaded_image() {
    let profile = support::directory();
    let workspace = support::directory();
    let source = "plot.png";
    let markdown = format!("![Plot]({source})");
    let workspace_png = workspace.path().join(source);
    let png = fixture(image::ImageFormat::Png);
    fs::write(&workspace_png, &png).unwrap();
    let original = fs::symlink_metadata(&workspace_png).unwrap();

    let provider = Arc::new(Vision(FakeProvider::new(vec![support::response(vec![
        ProviderEvent::Text(markdown.clone()),
        ProviderEvent::Done,
    ])])));
    let service = start_persistent_service(
        profile.path(),
        provider,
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
    let chat = client
        .create("fake", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    let jpeg = fixture(image::ImageFormat::Jpeg);
    let upload = client
        .upload_image(&chat.id, "attachment.jpg", &jpeg)
        .await
        .unwrap();
    let managed_file = profile
        .path()
        .join("images")
        .join(format!("{}.image", upload.id));
    client
        .submit_images(&chat.id, "Show the workspace plot", &[upload])
        .await
        .unwrap();
    let completed = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let current = client.get(&chat.id).await.unwrap();
            if current
                .operation
                .as_ref()
                .is_some_and(|op| !op.state.active())
            {
                break current;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        completed.operation.unwrap().state,
        OperationState::Completed
    );
    assert!(
        matches!(completed.messages.last(), Some(Message::Assistant { text, .. }) if text == &markdown)
    );

    // Exercise the request a Markdown renderer makes for that workspace path.
    let route = format!("/v1/conversations/{}/markdown-image", chat.id);
    assert_eq!(
        client
            .call("POST", &route, Some(json!({"source": source})))
            .await
            .unwrap(),
        json!({"base64": STANDARD.encode(&png)})
    );
    assert_eq!(fs::read(&managed_file).unwrap(), jpeg);

    client.delete(&chat.id).await.unwrap();
    assert_eq!(client.get(&chat.id).await, Err(Error::Api(404)));
    assert!(!managed_file.try_exists().unwrap());
    assert_eq!(fs::read(&workspace_png).unwrap(), png);
    let remaining = fs::symlink_metadata(&workspace_png).unwrap();
    assert!(remaining.is_file());
    assert_eq!(
        (remaining.dev(), remaining.ino()),
        (original.dev(), original.ino())
    );
    assert_eq!(remaining.modified().unwrap(), original.modified().unwrap());
    service.close().await.unwrap();
}

struct Vision(Arc<FakeProvider>);
#[async_trait]
impl ChatProvider for Vision {
    async fn accepts_images(&self, _: &str, _: CancellationToken) -> Result<bool> {
        Ok(true)
    }
    fn stream(&self, request: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        self.0.stream(request)
    }
}

#[tokio::test]
async fn legacy_imported_assets_still_load_and_fork_but_new_attach_calls_fail() {
    let profile = support::directory();
    let workspace = support::directory();
    let call = ToolCall {
        id: new_id(),
        name: "attach_image".into(),
        arguments: json!({"source":"legacy.png"}).as_object().unwrap().clone(),
    };
    let chat = FakeProvider::new(vec![
        support::response(vec![
            ProviderEvent::ToolCall(ToolCall {
                id: new_id(),
                ..call.clone()
            }),
            ProviderEvent::Done,
        ]),
        support::answer(),
    ]);
    let provider = Arc::new(Vision(chat.clone()));
    let mut record = Conversation::new(
        ConversationOptions::new(
            provider.clone(),
            "fake",
            fs::canonicalize(workspace.path())
                .unwrap()
                .display()
                .to_string(),
        ),
        None,
    )
    .unwrap()
    .record();
    let png = fixture(image::ImageFormat::Png);
    fs::write(workspace.path().join("legacy.png"), &png).unwrap();
    let images = ImageStore::open(profile.path().join("images"))
        .await
        .unwrap();
    let image = images
        .put(new_id(), "Imported image".into(), png.clone())
        .await
        .unwrap();
    let reference = format!("![Plot](asset:{})", image.id);
    record.configuration.as_mut().unwrap().instructions_frozen = true;
    record.operation = Some(Operation {
        id: new_id(),
        state: OperationState::Completed,
        kind: None,
        error: None,
    });
    record.resources.push(ResourceRef {
        id: image.id.clone(),
        call_id: call.id.clone(),
        kind: ResourceKind::Image,
    });
    record.messages = vec![
        Message::User {
            audio_account: None,
            audio: vec![],
            paste_ranges: vec![],
            id: new_id(),
            text: "Show an image".into(),
            images: vec![],
            files: vec![],
        },
        Message::Assistant {
            id: new_id(),
            text: String::new(),
            calls: vec![call.clone()],
            status: MessageStatus::Completed,
        },
        Message::Tool {
            id: new_id(),
            call_id: call.id.clone(),
            text: reference.clone(),
            outcome: ToolOutcome::Completed,
            details: Some(ToolDetails::Image {
                image: image.clone(),
                origin: "imported".into(),
            }),
        },
        Message::Assistant {
            id: new_id(),
            text: reference.clone(),
            calls: vec![],
            status: MessageStatus::Completed,
        },
    ];
    let store = JsonConversationStore::open(profile.path().join("conversations"))
        .await
        .unwrap();
    store.save(record.clone()).await.unwrap();
    store.close().await.unwrap();
    let service = start_persistent_service(
        profile.path(),
        provider,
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
    let fork = client.fork(&record.id).await.unwrap();
    assert_eq!(fork.messages, record.messages);
    client.delete(&record.id).await.unwrap();
    assert_eq!(
        STANDARD
            .decode(client.read_image(&image.id).await.unwrap().base64)
            .unwrap(),
        png
    );
    client
        .submit(&fork.id, "Show the plot again")
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let current = client.get(&fork.id).await.unwrap();
            if current
                .operation
                .as_ref()
                .is_some_and(|op| !op.state.active())
            {
                assert_eq!(current.operation.unwrap().state, OperationState::Completed);
                assert!(matches!(
                    current.messages.iter().rev().nth(1),
                    Some(Message::Tool {
                        outcome: ToolOutcome::Failed,
                        details: None,
                        ..
                    })
                ));
                assert_eq!(current.resources.len(), 1);
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    {
        let requests = chat.requests.lock().unwrap();
        assert_eq!(requests.len(), 2);
        for request in requests.iter() {
            assert!(request.tools.iter().all(|t| t.name != "attach_image"));
            assert!(request.images.is_empty());
            for guidance in [
                "asset:<uuid>",
                "figures/plot%20final.png",
                "https://example.com/image.png",
                "contacts the host automatically when the image comes into view",
            ] {
                assert!(
                    request.instructions.contains(guidance),
                    "missing: {guidance}"
                );
            }
        }
    }
    client.delete(&fork.id).await.unwrap();
    assert!(client.read_image(&image.id).await.is_err());
    assert_eq!(
        fs::read_dir(profile.path().join("images")).unwrap().count(),
        0
    );
    service.close().await.unwrap();
}
