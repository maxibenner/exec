mod support;

use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::STANDARD};
use exec_agent::{
    Error, Result,
    content_fetch::{ContentFetcher, PageResponse, PageTransport, Resolver},
    core::*,
    images::ImageStore,
    service::start_persistent_service,
    tools::{create_attach_image_tool, create_attach_image_tool_with},
};
use futures_util::stream::{self, BoxStream};
use serde_json::json;
use std::{
    collections::VecDeque,
    fs,
    io::Cursor,
    net::SocketAddr,
    os::unix::fs::symlink,
    path::Path,
    sync::{Arc, Mutex},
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

fn args(source: &str) -> Arguments {
    json!({"source":source}).as_object().unwrap().clone()
}

fn call(source: &str) -> support::Script {
    support::response(vec![
        ProviderEvent::ToolCall(ToolCall {
            id: new_id(),
            name: "attach_image".into(),
            arguments: args(source),
        }),
        ProviderEvent::Done,
    ])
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

async fn until_http(
    client: &AgentClient,
    id: &str,
    done: impl Fn(&ConversationSnapshot) -> bool,
) -> ConversationSnapshot {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let snapshot = client.get(id).await.unwrap();
            if done(&snapshot) {
                return snapshot;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn approved_local_import_is_display_only_and_persists_until_last_owner_is_deleted() {
    let profile = support::directory();
    let workspace = support::directory();
    let source = "plot final.png";
    let chat = FakeProvider::new(vec![call(source), support::answer()]);
    let provider = Arc::new(Vision(chat.clone()));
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
        .create_with_settings(
            "fake",
            workspace.path().to_str().unwrap(),
            SessionSettings {
                auto_approve: false,
                ..SessionSettings::default()
            },
        )
        .await
        .unwrap();
    client.submit(&c.id, "Display the plot").await.unwrap();
    // The file does not exist during preparation. No read or publication happens here.
    let decision = until_http(&client, &c.id, |s| s.approval.is_some())
        .await
        .approval
        .unwrap();
    assert!(decision.description.ends_with(source));
    assert!(decision.description.contains("stored") && decision.description.contains("sync"));
    assert_eq!(
        fs::read_dir(profile.path().join("images")).unwrap().count(),
        0
    );
    let png = fixture(image::ImageFormat::Png);
    fs::write(workspace.path().join(source), &png).unwrap();
    client
        .approve(&c.id, &decision.operation_id, &decision.id, true)
        .await
        .unwrap();
    let completed = until_http(&client, &c.id, |s| {
        s.operation.as_ref().unwrap().state == OperationState::Completed
    })
    .await;
    let (image, result) = completed
        .messages
        .iter()
        .find_map(|message| match message {
            Message::Tool {
                outcome: ToolOutcome::Completed,
                details: Some(ToolDetails::Image { image, origin }),
                text,
                ..
            } if origin == "imported" => Some((image, text)),
            _ => None,
        })
        .unwrap();
    let reference = format!("![Description](asset:{})", image.id);
    assert!(result.contains(&format!("\n\n{reference}\n\n")));
    assert!(result.contains("own paragraph"));
    {
        let requests = chat.requests.lock().unwrap();
        assert!(requests[0].tools.iter().any(|t| t.name == "attach_image"));
        assert!(requests[1].images.is_empty());
        assert!(
            requests[1].messages.iter().any(
                |m| matches!(m, ContextMessage::Tool { text, .. } if text.contains(&reference))
            )
        );
    }
    fs::write(workspace.path().join(source), b"changed after approval").unwrap();
    let fork = client.fork(&c.id).await.unwrap();
    service.close().await.unwrap();

    let restarted = start_persistent_service(
        profile.path(),
        provider,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(restarted.address).unwrap();
    assert!(
        client
            .get(&fork.id)
            .await
            .unwrap()
            .messages
            .iter()
            .any(|m| m.text().contains(&reference))
    );
    client.delete(&c.id).await.unwrap();
    assert_eq!(
        STANDARD
            .decode(client.read_image(&image.id).await.unwrap().base64)
            .unwrap(),
        png
    );
    client.delete(&fork.id).await.unwrap();
    assert!(client.read_image(&image.id).await.is_err());
    assert!(
        !profile
            .path()
            .join("images")
            .join(format!("{}.image", image.id))
            .exists()
    );
    restarted.close().await.unwrap();
}

fn context(workspace: &Path) -> ToolContext {
    ToolContext {
        available_images: vec![],
        available_files: vec![],
        capture_preview: None,
        conversation_id: new_id(),
        operation_id: new_id(),
        search_model: None,
        call_id: new_id(),
        model: "fake".into(),
        workspace: workspace.display().to_string(),
        cancel: CancellationToken::new(),
    }
}

#[tokio::test]
async fn local_opt_in_accepts_workspace_and_temp_but_rejects_symlinks_special_files_and_oversize() {
    let root = support::directory();
    let workspace = support::directory();
    let system_tmp = support::directory();
    let backend_temp = tempfile::tempdir().unwrap();
    let store = ImageStore::open(root.path().join("images")).await.unwrap();
    let jpeg = fixture(image::ImageFormat::Jpeg);
    let tmp_path = system_tmp.path().join("image.jpg");
    let backend_path = backend_temp.path().join("image.jpg");
    let workspace_path = workspace.path().join("image.jpg");
    for path in [&tmp_path, &backend_path, &workspace_path] {
        fs::write(path, &jpeg).unwrap();
    }
    let ctx = context(workspace.path());
    let tool = create_attach_image_tool(store.clone(), true);
    let disabled = create_attach_image_tool(store, false);
    assert!(
        disabled
            .prepare(args("image.jpg"), ctx.clone())
            .await
            .is_err()
    );
    assert!(
        disabled
            .prepare(args(tmp_path.to_str().unwrap()), ctx.clone())
            .await
            .is_err()
    );
    for path in [
        workspace_path,
        backend_path,
        fs::canonicalize(&tmp_path).unwrap(),
        tmp_path.clone(),
    ] {
        let result = tool
            .prepare(args(path.to_str().unwrap()), ctx.clone())
            .await
            .unwrap()
            .execute_output()
            .await
            .unwrap();
        assert!(
            matches!(result.details, Some(ToolDetails::Image { image, .. }) if image.media_type == "image/jpeg")
        );
    }
    symlink(&tmp_path, workspace.path().join("link.jpg")).unwrap();
    symlink(system_tmp.path(), workspace.path().join("linked-dir")).unwrap();
    fs::File::create(workspace.path().join("oversized.png"))
        .unwrap()
        .set_len(8 * 1024 * 1024 + 1)
        .unwrap();
    let fifo = std::ffi::CString::new(workspace.path().join("fifo").to_str().unwrap()).unwrap();
    // SAFETY: the isolated fixture path is NUL-terminated and valid for the call.
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    assert!(
        tool.prepare(args("../image.jpg"), ctx.clone())
            .await
            .is_err()
    );
    for path in [
        "link.jpg",
        "linked-dir/image.jpg",
        "fifo",
        "oversized.png",
        "/outside-exec-import-roots.png",
    ] {
        let prepared = tool.prepare(args(path), ctx.clone()).await.unwrap();
        let result = tokio::time::timeout(Duration::from_secs(3), prepared.execute_output())
            .await
            .unwrap();
        assert!(matches!(result, Err(Error::Tool(_))), "accepted {path}");
    }
}

#[derive(Default)]
struct PublicFixture {
    resolved: Mutex<Vec<String>>,
    requests: Mutex<Vec<String>>,
    responses: Mutex<VecDeque<PageResponse>>,
    entered: CancellationToken,
}

#[async_trait]
impl Resolver for PublicFixture {
    async fn resolve(&self, host: &str) -> Result<Vec<SocketAddr>> {
        self.resolved.lock().unwrap().push(host.into());
        let mut addresses = vec!["1.1.1.1:443".parse().unwrap()];
        if host == "private.example.com" {
            addresses.push("127.0.0.1:443".parse().unwrap());
        }
        Ok(addresses)
    }
}

#[async_trait]
impl PageTransport for PublicFixture {
    async fn get(
        &self,
        url: &reqwest::Url,
        addresses: &[SocketAddr],
        _: CancellationToken,
    ) -> Result<PageResponse> {
        assert_eq!(url.scheme(), "https");
        assert_eq!(addresses, ["1.1.1.1:443".parse().unwrap()]);
        self.requests.lock().unwrap().push(url.to_string());
        self.entered.cancel();
        self.responses
            .lock()
            .unwrap()
            .pop_front()
            .ok_or(Error::Internal)
    }
}

fn response(status: u16, mime: &str, location: Option<&str>, bytes: Vec<u8>) -> PageResponse {
    PageResponse {
        status,
        content_type: mime.into(),
        location: location.map(str::to_owned),
        body: Box::pin(stream::iter([Ok(bytes::Bytes::from(bytes))])),
    }
}

fn remote(
    store: Arc<ImageStore>,
    responses: Vec<PageResponse>,
) -> (Arc<dyn Tool>, Arc<PublicFixture>) {
    let fixture = Arc::new(PublicFixture {
        responses: Mutex::new(responses.into()),
        ..Default::default()
    });
    let tool = create_attach_image_tool_with(
        store,
        false,
        ContentFetcher::new(fixture.clone(), fixture.clone()),
    );
    (tool, fixture)
}

#[tokio::test]
async fn https_import_does_not_resolve_or_download_before_approval_and_pins_each_public_hop() {
    let root = support::directory();
    let store = ImageStore::open(root.path().join("images")).await.unwrap();
    let (tool, fixture) = remote(
        store.clone(),
        vec![
            response(
                302,
                "text/html",
                Some("https://cdn.example.com/plot"),
                vec![],
            ),
            response(
                200,
                "IMAGE/PNG; charset=binary",
                None,
                self::fixture(image::ImageFormat::Png),
            ),
        ],
    );
    let source = "https://example.com/plot?quality=high#preview";
    let provider = FakeProvider::new(vec![
        call(source),
        support::answer(),
        call(source),
        support::answer(),
    ]);
    let conversation = support::conversation(provider, vec![tool]);
    for approved in [false, true] {
        let submission = conversation.submit("Show the image".into()).unwrap();
        let pending = support::approval(&conversation).await;
        assert!(pending.description.ends_with(source));
        assert!(pending.description.contains("contacts example.com"));
        assert!(fixture.resolved.lock().unwrap().is_empty());
        assert!(fixture.requests.lock().unwrap().is_empty());
        assert!(conversation.record().resources.is_empty());
        assert!(conversation.resolve_approval(&pending.operation_id, &pending.id, approved));
        assert_eq!(
            support::complete(submission).await.state,
            OperationState::Completed
        );
    }
    assert_eq!(
        support::outcomes(&conversation),
        [ToolOutcome::Denied, ToolOutcome::Completed]
    );
    assert_eq!(
        *fixture.resolved.lock().unwrap(),
        ["example.com", "cdn.example.com"]
    );
    assert_eq!(
        *fixture.requests.lock().unwrap(),
        [
            "https://example.com/plot?quality=high",
            "https://cdn.example.com/plot"
        ]
    );
    let record = conversation.record();
    record.validate().unwrap();
    assert_eq!(record.resources.len(), 1);
    assert_eq!(record.resources[0].kind, ResourceKind::Image);
    assert!(store.read(&record.resources[0].id).await.is_ok());
}

#[tokio::test]
async fn https_import_blocks_private_redirects_wrong_type_invalid_bytes_and_oversize_and_cancels() {
    let root = support::directory();
    let store = ImageStore::open(root.path().join("images")).await.unwrap();
    let source = "https://example.com/plot";
    let ctx = context(root.path());
    for response in [
        response(
            302,
            "text/html",
            Some("https://private.example.com/plot"),
            vec![],
        ),
        response(200, "image/svg+xml", None, fixture(image::ImageFormat::Png)),
        response(200, "image/png", None, b"not a PNG".to_vec()),
        PageResponse {
            status: 200,
            content_type: "image/jpeg".into(),
            location: None,
            body: Box::pin(stream::iter([
                Ok(bytes::Bytes::from(vec![0; 8 * 1024 * 1024])),
                Ok(bytes::Bytes::from_static(b"x")),
            ])),
        },
    ] {
        let (tool, fixture) = remote(store.clone(), vec![response]);
        for blocked in [
            "http://example.com/plot",
            "https://user:pass@example.com/plot",
            "https://127.0.0.1/plot",
            "file:///tmp/plot.png",
        ] {
            assert!(tool.prepare(args(blocked), ctx.clone()).await.is_err());
        }
        assert!(fixture.resolved.lock().unwrap().is_empty());
        let prepared = tool.prepare(args(source), ctx.clone()).await.unwrap();
        assert!(matches!(
            prepared.execute_output().await,
            Err(Error::Tool(_))
        ));
        assert_eq!(*fixture.requests.lock().unwrap(), [source]);
    }
    let pending = PageResponse {
        status: 200,
        content_type: "image/png".into(),
        location: None,
        body: Box::pin(stream::pending()),
    };
    let (tool, fixture) = remote(store, vec![pending]);
    let prepared = tool.prepare(args(source), ctx.clone()).await.unwrap();
    let importing = tokio::spawn(prepared.execute_output());
    tokio::time::timeout(Duration::from_secs(3), fixture.entered.cancelled())
        .await
        .unwrap();
    ctx.cancel.cancel();
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(3), importing)
            .await
            .unwrap()
            .unwrap(),
        Err(Error::Cancelled)
    ));
    assert_eq!(fs::read_dir(root.path().join("images")).unwrap().count(), 0);
}
