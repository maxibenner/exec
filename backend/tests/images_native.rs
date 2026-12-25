use support::client::AgentClient;
mod support;
use async_trait::async_trait;
use exec_agent::{Result, core::*, images::ImageStore, native::*, service::*};
use futures_util::{
    StreamExt,
    stream::{self, BoxStream},
};
use serde_json::json;
use std::{
    io::Cursor,
    os::unix::fs::{PermissionsExt, symlink},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;
fn png() -> Vec<u8> {
    let mut out = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 2)
        .write_to(&mut out, image::ImageFormat::Png)
        .unwrap();
    out.into_inner()
}
#[derive(Default)]
struct Provider {
    requests: Mutex<Vec<ProviderRequest>>,
    generated: AtomicUsize,
    entered: CancellationToken,
    release: CancellationToken,
}
#[async_trait]
impl ChatProvider for Provider {
    async fn accepts_images(&self, _: &str, _: CancellationToken) -> Result<bool> {
        Ok(true)
    }
    fn supports_image_generation(&self) -> bool {
        true
    }
    fn connections(&self) -> Vec<ProviderConnection> {
        vec![ProviderConnection {
            id: "openai".into(),
            name: "Test".into(),
            connected: true,
            email: None,
            source: "fake".into(),
            manageable: false,
            blocked: false,
        }]
    }
    async fn generate_image(
        &self,
        input: ImageGeneration,
        _: CancellationToken,
    ) -> Result<GeneratedImage> {
        assert_eq!(input.prompt, "a small cat");
        self.generated.fetch_add(1, Ordering::SeqCst);
        Ok(GeneratedImage { bytes: png() })
    }
    fn stream(&self, r: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        self.requests.lock().unwrap().push(r.clone());
        let last = r
            .messages
            .iter()
            .rev()
            .find(|m| !matches!(m, ContextMessage::ToolAvailability { .. }));
        if matches!(last, Some(ContextMessage::User { text }) if text == "hold for queued image") {
            let entered = self.entered.clone();
            let release = self.release.clone();
            return Box::pin(async_stream::try_stream! {
                entered.cancel();
                tokio::select! { _ = release.cancelled() => {}, _ = r.cancel.cancelled() => {} }
                yield ProviderEvent::Text("Ready".into());
                yield ProviderEvent::Done;
            });
        }
        let events = match last {
            Some(ContextMessage::User { text }) if text == "generate" => vec![
                ProviderEvent::ToolCall(ToolCall {
                    id: new_id(),
                    name: "generate_image".into(),
                    arguments: json!({"prompt":"a small cat","transparent_background":false})
                        .as_object()
                        .unwrap()
                        .clone(),
                }),
                ProviderEvent::Done,
            ],
            Some(ContextMessage::User { text }) if text == "capture" => vec![
                ProviderEvent::ToolCall(ToolCall {
                    id: new_id(),
                    name: "take_screenshot".into(),
                    arguments: json!({"target":"desktop","window_id":0})
                        .as_object()
                        .unwrap()
                        .clone(),
                }),
                ProviderEvent::Done,
            ],
            _ => vec![ProviderEvent::Text("Done".into()), ProviderEvent::Done],
        };
        Box::pin(stream::iter(events.into_iter().map(Ok)))
    }
}
async fn terminal(client: &AgentClient, id: &str) -> ConversationSnapshot {
    let mut events = client.events(id, CancellationToken::new());
    tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(frame) = events.next().await {
            match frame.unwrap() {
                ServiceEvent::Snapshot { snapshot }
                | ServiceEvent::Runtime {
                    snapshot: Some(snapshot),
                    ..
                } if snapshot
                    .operation
                    .as_ref()
                    .is_some_and(|o| !o.state.active()) =>
                {
                    return snapshot;
                }
                _ => {}
            }
        }
        panic!("no settlement")
    })
    .await
    .unwrap()
}
#[tokio::test]
async fn active_image_uploads_queue_once_and_survive_cancellation() {
    for cancel in [false, true] {
        let root = support::directory();
        let workspace = support::directory();
        let provider = Arc::new(Provider::default());
        let service = start_persistent_service(
            root.path(),
            provider.clone(),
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
        let conversation = client
            .create("test", workspace.path().to_str().unwrap())
            .await
            .unwrap();
        let other = client
            .create("test", workspace.path().to_str().unwrap())
            .await
            .unwrap();
        let foreign = client
            .upload_image(&other.id, "foreign.png", &png())
            .await
            .unwrap();
        let receipt = client
            .submit(&conversation.id, "hold for queued image")
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(5), provider.entered.cancelled())
            .await
            .unwrap();
        let image = client
            .upload_image(&conversation.id, "queued.png", &png())
            .await
            .unwrap();
        let unused = client
            .upload_image(&conversation.id, "unused.png", &png())
            .await
            .unwrap();
        client
            .release_image(&conversation.id, &unused.id)
            .await
            .unwrap();
        assert!(client.read_image(&unused.id).await.is_err());
        let route = format!("/v1/conversations/{}/steer", conversation.id);
        let operation = receipt.as_str();
        for (operation, images) in [
            (operation.to_owned(), vec![unused]),
            (operation.to_owned(), vec![foreign]),
            (operation.to_owned(), vec![image.clone(); 601]),
            (new_id(), vec![image.clone()]),
        ] {
            assert!(
                client
                    .call(
                        "POST",
                        &route,
                        Some(json!({"operationID":operation,"text":"","images":images}))
                    )
                    .await
                    .is_err()
            );
        }
        let queued = client
            .call(
                "POST",
                &route,
                Some(json!({"operationID":operation,"text":"","images":[image]})),
            )
            .await
            .unwrap();
        assert!(
            client
                .release_image(&conversation.id, &image.id)
                .await
                .is_err()
        );
        assert_eq!(provider.requests.lock().unwrap().len(), 1);
        if cancel {
            client
                .call(
                    "POST",
                    &format!("/v1/conversations/{}/cancel", conversation.id),
                    Some(json!({"operationID":operation})),
                )
                .await
                .unwrap();
        } else {
            provider.release.cancel();
        }
        let snapshot = terminal(&client, &conversation.id).await;
        if cancel {
            assert_eq!(
                snapshot.operation.unwrap().state,
                OperationState::Interrupted
            );
            assert!(
                matches!(&snapshot.pending_input[..], [Message::User { images, text, .. }] if images == std::slice::from_ref(&image) && text.is_empty())
            );
            assert_eq!(provider.requests.lock().unwrap().len(), 1);
        } else {
            assert_eq!(snapshot.operation.unwrap().state, OperationState::Completed);
            assert!(snapshot.pending_input.is_empty());
            assert_eq!(
                snapshot
                    .messages
                    .iter()
                    .filter(|m| m.id() == queued["messageID"].as_str().unwrap())
                    .count(),
                1
            );
            let requests = provider.requests.lock().unwrap();
            assert_eq!(requests.len(), 2);
            assert!(requests[0].images.is_empty());
            assert_eq!(requests[1].images.values().map(Vec::len).sum::<usize>(), 1);
        }
        assert!(
            client
                .call(
                    "POST",
                    &route,
                    Some(json!({"operationID":operation,"text":"","images":[image]}))
                )
                .await
                .is_err()
        );
        service.close().await.unwrap();
        // Restart validates ownership and queued image-only input without replaying it.
        let restored = start_persistent_service(
            root.path(),
            provider.clone(),
            false,
            "127.0.0.1:0".parse().unwrap(),
            support::http_access(),
        )
        .await
        .unwrap();
        let client = AgentClient::new(restored.address).unwrap();
        let snapshot = client
            .call(
                "GET",
                &format!("/v1/conversations/{}", conversation.id),
                None,
            )
            .await
            .unwrap();
        if cancel {
            assert_eq!(snapshot["pendingInput"][0]["images"][0]["id"], image.id);
        }
        assert!(client.read_image(&image.id).await.is_ok());
        restored.close().await.unwrap();
    }
}

#[tokio::test]
async fn uploaded_and_generated_images_survive_restart_and_last_fork_owns_deletion() {
    let root = support::directory();
    let workspace = support::directory();
    let p = Arc::new(Provider::default());
    let service = start_persistent_service(
        root.path(),
        p.clone(),
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create_with_settings(
            "test",
            workspace.path().to_str().unwrap(),
            SessionSettings::default(),
        )
        .await
        .unwrap();
    let image = client
        .upload_image(&c.id, "input.png", &png())
        .await
        .unwrap();
    assert_eq!(
        std::fs::metadata(
            root.path()
                .join("sessions")
                .join(&c.id)
                .join("images")
                .join(format!("{}.png", image.id))
        )
        .unwrap()
        .permissions()
        .mode()
            & 0o777,
        0o600
    );
    let route = |cid: &str, asset: &str| format!("/v1/conversations/{cid}/images/{asset}");
    let input_route = route(&c.id, &image.id);
    // Merely uploading into the right conversation is not a transcript reference.
    assert_eq!(
        client.call("GET", &input_route, None).await,
        Err(exec_agent::Error::Api(404))
    );
    client
        .submit_images(&c.id, "", std::slice::from_ref(&image))
        .await
        .unwrap();
    let snapshot = terminal(&client, &c.id).await;
    assert_eq!(snapshot.operation.unwrap().state, OperationState::Completed);
    assert_eq!(snapshot.metadata.title.as_deref(), Some("Image"));
    assert_eq!(p.requests.lock().unwrap()[0].images[&0].len(), 1);
    client.submit(&c.id, "generate").await.unwrap();
    let snapshot = terminal(&client, &c.id).await;
    assert_eq!(snapshot.operation.unwrap().state, OperationState::Completed);
    let generated = snapshot
        .messages
        .iter()
        .find_map(|m| match m {
            Message::Tool {
                details: Some(ToolDetails::Image { image, origin }),
                ..
            } if origin == "generated" => Some(image.clone()),
            _ => None,
        })
        .unwrap();
    assert_eq!(p.generated.load(Ordering::SeqCst), 1);
    assert!(p.requests.lock().unwrap().last().unwrap().images.len() >= 2);
    use base64::{Engine, engine::general_purpose::STANDARD};
    let payload = json!({"data": STANDARD.encode(png()), "mediaType":"image/png"});
    for id in [&image.id, &generated.id] {
        assert_eq!(
            client.call("GET", &route(&c.id, id), None).await.unwrap(),
            payload
        );
    }
    let anonymous = reqwest::get(format!("http://{}{input_route}", service.address))
        .await
        .unwrap();
    assert_eq!(anonymous.status(), 401);
    for invalid in [route("bad", &image.id), route(&c.id, "bad")] {
        assert_eq!(
            client.call("GET", &invalid, None).await,
            Err(exec_agent::Error::Api(400))
        );
    }
    let other = client
        .create("test", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    client
        .submit(&other.id, &format!("![Guess](asset:{})", generated.id))
        .await
        .unwrap();
    terminal(&client, &other.id).await;
    assert_eq!(
        client
            .call("GET", &route(&other.id, &generated.id), None)
            .await,
        Err(exec_agent::Error::Api(404))
    );
    let fork = client.fork(&c.id).await.unwrap();
    service.close().await.unwrap();
    let service = start_persistent_service(
        root.path(),
        p,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    client.delete(&c.id).await.unwrap();
    assert!(client.read_image(&generated.id).await.is_ok());
    assert!(client.read_image(&image.id).await.is_ok());
    client.delete(&fork.id).await.unwrap();
    assert!(client.read_image(&generated.id).await.is_err());
    assert!(
        !root
            .path()
            .join("sessions")
            .join(&fork.id)
            .join("images")
            .join(format!("{}.png", generated.id))
            .exists()
    );
    assert!(
        !root
            .path()
            .join("sessions")
            .join(&fork.id)
            .join("images")
            .join(format!("{}.png", image.id))
            .exists()
    );
    service.close().await.unwrap();
}
#[tokio::test]
async fn managed_image_extension_follows_decoded_bytes_and_preserves_uuid_ownership() {
    let root = support::directory();
    let directory = root.path().join("images");
    let store = ImageStore::open(directory.clone()).await.unwrap();
    let id = new_id();
    let mut jpeg = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 2)
        .write_to(&mut jpeg, image::ImageFormat::Jpeg)
        .unwrap();
    let image = store
        .put(id.clone(), "misleading.png".into(), jpeg.into_inner())
        .await
        .unwrap();
    let jpg = directory.join(format!("{id}.jpg"));
    let png_path = directory.join(format!("{id}.png"));
    assert!(jpg.is_file() && !png_path.exists());
    assert!(
        store
            .put(id.clone(), "new.png".into(), png())
            .await
            .is_err()
    );
    assert!(store.load(&image).await.is_ok());
    std::fs::rename(&jpg, &png_path).unwrap();
    assert!(store.read(&id).await.is_err());
    std::fs::rename(&png_path, &jpg).unwrap();
    store.delete(vec![id]).await.unwrap();
    assert!(!jpg.exists());
}

#[tokio::test]
async fn image_store_rejects_bad_data_tampering_and_symlinks_without_overwrite() {
    let root = support::directory();
    let store = ImageStore::open(root.path().join("images")).await.unwrap();
    let id = new_id();
    assert!(
        store
            .put(id.clone(), "bad".into(), b"not an image".to_vec())
            .await
            .is_err()
    );
    let image = store.put(id.clone(), "valid".into(), png()).await.unwrap();
    assert!(
        store
            .put(id.clone(), "overwrite".into(), png())
            .await
            .is_err()
    );
    let mut changed = image.clone();
    changed.sha256 = "0".repeat(64);
    assert!(store.load(&changed).await.is_err());
    let path = root.path().join("images").join(format!("{id}.png"));
    std::fs::remove_file(&path).unwrap();
    symlink("missing", &path).unwrap();
    assert!(store.read(&id).await.is_err());
    let mut invalid = image;
    invalid.byte_count = usize::MAX;
    assert!(invalid.validate().is_err());
}
#[tokio::test]
async fn native_http_requests_os_permission_on_use_and_requires_exact_result() {
    let root = support::directory();
    let workspace = support::directory();
    let p = Arc::new(Provider::default());
    let hub = Arc::new(NativeHub::default());
    let service = start_persistent_service_with_native(
        root.path(),
        p.clone(),
        false,
        "127.0.0.1:0".parse().unwrap(),
        hub.clone(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let cancel = CancellationToken::new();
    let mut native = client.native_events(false, cancel.clone());
    let frontend = match native.next().await.unwrap().unwrap() {
        NativeEvent::Registered { frontend_id } => frontend_id,
        _ => panic!("missing registration"),
    };
    let c = client
        .create_with_settings(
            "test",
            workspace.path().to_str().unwrap(),
            SessionSettings::default(),
        )
        .await
        .unwrap();
    assert!(!client.desktop_permission(&c.id).await.unwrap().enabled);
    client
        .set_desktop_permission(
            &c.id,
            &DesktopPermission {
                frontend_id: Some(frontend.clone()),
                enabled: true,
            },
        )
        .await
        .unwrap();
    let operation = client.submit(&c.id, "capture").await.unwrap();
    let request = match native.next().await.unwrap().unwrap() {
        NativeEvent::Request { request } => request,
        _ => panic!("missing native request"),
    };
    assert_eq!(request.operation_id, operation);
    assert_eq!(request.frontend_id, frontend);
    let mut wrong = request.clone();
    wrong.call_id = "stale-call".into();
    assert!(
        client
            .native_reply(&NativeReply {
                request: wrong,
                result: NativePayload::Failed
            })
            .await
            .is_err()
    );
    use base64::Engine;
    // A request can reach the adapter before OS consent, but screen data cannot return yet.
    assert!(
        client
            .native_reply(&NativeReply {
                request: request.clone(),
                result: NativePayload::Image {
                    base64: base64::engine::general_purpose::STANDARD.encode(png())
                },
            })
            .await
            .is_err()
    );
    client.native_os_permission(&frontend, true).await.unwrap();
    client
        .native_reply(&NativeReply {
            request: request.clone(),
            result: NativePayload::Image {
                base64: base64::engine::general_purpose::STANDARD.encode(png()),
            },
        })
        .await
        .unwrap();
    assert!(
        client
            .native_reply(&NativeReply {
                request,
                result: NativePayload::Failed
            })
            .await
            .is_err()
    );
    let snapshot = terminal(&client, &c.id).await;
    assert_eq!(snapshot.operation.unwrap().state, OperationState::Completed);
    assert!(snapshot.messages.iter().any(|m|matches!(m,Message::Tool{details:Some(ToolDetails::Image{origin,..}),..}if origin=="screenshot")));
    let fork = client.fork(&c.id).await.unwrap();
    assert!(!client.desktop_permission(&fork.id).await.unwrap().enabled);
    client.native_os_permission(&frontend, false).await.unwrap();
    assert!(client.desktop_permission(&c.id).await.unwrap().enabled);
    assert!(!hub.approved(&c.id));
    client.native_os_permission(&frontend, true).await.unwrap();
    assert!(client.desktop_permission(&c.id).await.unwrap().enabled);
    client
        .set_desktop_permission(
            &c.id,
            &DesktopPermission {
                frontend_id: Some(frontend),
                enabled: true,
            },
        )
        .await
        .unwrap();
    drop(native);
    cancel.cancel();
    tokio::time::timeout(Duration::from_secs(3), async {
        while client.desktop_permission(&c.id).await.unwrap().enabled {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    service.close().await.unwrap();
}
#[tokio::test]
async fn denial_never_consumes_generation_quota_or_creates_image_references() {
    let root = support::directory();
    let workspace = support::directory();
    let p = Arc::new(Provider::default());
    let service = start_persistent_service(
        root.path(),
        p.clone(),
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create_with_settings(
            "test",
            workspace.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    let operation = client.submit(&c.id, "generate").await.unwrap();
    let mut events = client.events(&c.id, CancellationToken::new());
    let approval = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let frame = events.next().await.unwrap().unwrap();
            let snapshot = match frame {
                ServiceEvent::Snapshot { snapshot }
                | ServiceEvent::Runtime {
                    snapshot: Some(snapshot),
                    ..
                } => snapshot,
                _ => continue,
            };
            if let Some(approval) = snapshot.approval {
                break approval;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(p.generated.load(Ordering::SeqCst), 0);
    assert!(client.get(&c.id).await.unwrap().resources.is_empty());
    client
        .approve(&c.id, &operation, &approval.id, false)
        .await
        .unwrap();
    let settled = terminal(&client, &c.id).await;
    assert!(settled.resources.is_empty());
    assert_eq!(p.generated.load(Ordering::SeqCst), 0);
    assert!(settled.messages.iter().any(|m| matches!(
        m,
        Message::Tool {
            outcome: ToolOutcome::Denied,
            ..
        }
    )));
    drop(events);
    service.close().await.unwrap();
}
#[tokio::test]
async fn releasing_unused_uploads_is_durable_and_preserves_other_fork_references() {
    let root = support::directory();
    let workspace = support::directory();
    let p = Arc::new(Provider::default());
    let service = start_persistent_service(
        root.path(),
        p,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    // These fixtures exercise chat requests, not optional metadata inference.
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let c = client
        .create("test", workspace.path().to_str().unwrap())
        .await
        .unwrap();
    // Exceed both the old 8 MiB asset cap and the default 12 MiB JSON cap.
    use image::{
        ImageEncoder,
        codecs::png::{CompressionType, FilterType, PngEncoder},
    };
    let mut large = Vec::new();
    PngEncoder::new_with_quality(
        &mut large,
        CompressionType::Uncompressed,
        FilterType::NoFilter,
    )
    .write_image(
        &vec![0; 2048 * 2048 * 3],
        2048,
        2048,
        image::ExtendedColorType::Rgb8,
    )
    .unwrap();
    let image = client
        .upload_image(&c.id, "draft.png", &large)
        .await
        .unwrap();
    assert_eq!(image.byte_count, large.len());
    let fork = client.fork(&c.id).await.unwrap();
    client.release_image(&c.id, &image.id).await.unwrap();
    assert!(client.get(&c.id).await.unwrap().resources.is_empty());
    assert!(client.read_image(&image.id).await.is_ok());
    client.release_image(&fork.id, &image.id).await.unwrap();
    assert!(client.read_image(&image.id).await.is_err());
    assert!(
        !root
            .path()
            .join("images")
            .join(format!("{}.png", image.id))
            .exists()
    );
    service.close().await.unwrap();
}

#[tokio::test]
async fn screenshot_consent_is_once_per_chat_and_auto_does_not_grant_manual_consent() {
    let root = support::directory();
    let workspace = support::directory();
    let hub = Arc::new(NativeHub::default());
    let service = start_persistent_service_with_native(
        root.path(),
        Arc::new(Provider::default()),
        false,
        "127.0.0.1:0".parse().unwrap(),
        hub.clone(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    let cancel = CancellationToken::new();
    let mut native = client.native_events(false, cancel.clone());
    let frontend = match native.next().await.unwrap().unwrap() {
        NativeEvent::Registered { frontend_id } => frontend_id,
        _ => panic!("missing registration"),
    };
    let c = client
        .create_with_settings(
            "test",
            workspace.path().to_str().unwrap(),
            SessionSettings::default(),
        )
        .await
        .unwrap();
    client
        .set_desktop_permission(
            &c.id,
            &DesktopPermission {
                frontend_id: Some(frontend.clone()),
                enabled: true,
            },
        )
        .await
        .unwrap();
    // Auto reaches the adapter even without OS consent, but records no manual grant.
    client.submit(&c.id, "capture").await.unwrap();
    let request = match native.next().await.unwrap().unwrap() {
        NativeEvent::Request { request } => request,
        _ => panic!("missing request"),
    };
    client
        .native_reply(&NativeReply {
            request,
            result: NativePayload::Failed,
        })
        .await
        .unwrap();
    terminal(&client, &c.id).await;
    assert!(!hub.approved(&c.id));
    client
        .update_settings(
            &c.id,
            SessionSettings {
                auto_approve: false,
                ..Default::default()
            },
        )
        .await
        .unwrap();
    // Denial sends nothing to the native channel and grants nothing.
    for approved in [false, true] {
        let operation = client.submit(&c.id, "capture").await.unwrap();
        let approval = tokio::time::timeout(Duration::from_secs(3), async {
            loop {
                if let Some(approval) = client.get(&c.id).await.unwrap().approval {
                    break approval;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        assert!(!hub.approved(&c.id));
        assert!(
            tokio::time::timeout(Duration::from_millis(30), native.next())
                .await
                .is_err()
        );
        client
            .approve(&c.id, &operation, &approval.id, approved)
            .await
            .unwrap();
        if approved {
            let request = match native.next().await.unwrap().unwrap() {
                NativeEvent::Request { request } => request,
                _ => panic!("missing request"),
            };
            client.native_os_permission(&frontend, true).await.unwrap();
            client
                .native_reply(&NativeReply {
                    request,
                    result: NativePayload::Failed,
                })
                .await
                .unwrap();
        }
        terminal(&client, &c.id).await;
        assert_eq!(hub.approved(&c.id), approved);
    }
    // The next manual request reuses consent instead of waiting for another approval.
    client.submit(&c.id, "capture").await.unwrap();
    let request = match tokio::time::timeout(Duration::from_secs(3), native.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap()
    {
        NativeEvent::Request { request } => request,
        _ => panic!("missing request"),
    };
    assert!(client.get(&c.id).await.unwrap().approval.is_none());
    client
        .native_reply(&NativeReply {
            request,
            result: NativePayload::Failed,
        })
        .await
        .unwrap();
    terminal(&client, &c.id).await;
    let fork = client.fork(&c.id).await.unwrap();
    assert!(!hub.approved(&fork.id));
    client.native_os_permission(&frontend, false).await.unwrap();
    assert!(!hub.approved(&c.id));
    cancel.cancel();
    drop(native);
    service.close().await.unwrap();
}
