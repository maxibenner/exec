use super::{super::*, *};
use crate::content_fetch::PageResponse;
use crate::service::read_test_support::*;
use futures_util::stream;
use std::{io::Cursor, sync::Mutex};

const SOURCE: &str = "https://example.com/plot.png";

fn png() -> Vec<u8> {
    let mut png = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(1, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    png.into_inner()
}

struct Fixture {
    public: Arc<PublicFixture>,
    host: Arc<Host>,
    route: String,
}

impl Fixture {
    async fn new(responses: Vec<PageResponse>, access: HttpAccess) -> Self {
        let public = Arc::new(PublicFixture {
            responses: Mutex::new(responses.into()),
            ..Default::default()
        });
        let mut images = MarkdownImages::new(false);
        images.fetcher = ContentFetcher::new(public.clone(), public.clone());
        let manager = Arc::new(AgentManager::default());
        let provider = Arc::new(NoInference);
        let record = manager
            .create(ConversationOptions::new(provider.clone(), "fake", ""))
            .await
            .unwrap();
        let host = Arc::new(Host {
            options: ServiceOptions {
                manager,
                provider,
                tools: vec![],
                address: "127.0.0.1:0".parse().unwrap(),
                access,
            },
            remote: None,
            stop: CancellationToken::new(),
            handlers: tokio_util::task::TaskTracker::new(),
            mutations: Arc::new(Semaphore::new(0)), // Read-only route has independent admission.
            investigations: Arc::new(tokio::sync::Semaphore::new(2)),
            markdown_images: images,
        });
        Self {
            public,
            host,
            route: format!("/v1/conversations/{}/markdown-image", record.id),
        }
    }

    fn request(&self, source: &str, local: bool, authorized: bool) -> Request<Body> {
        let mut request = Request::builder()
            .method("POST")
            .uri(&self.route)
            .header("Content-Type", "application/json");
        if local {
            request = request.extension(LoopbackPeer);
        }
        if authorized {
            request = request.header("Authorization", format!("Bearer {TOKEN}"));
        }
        request
            .body(Body::from(json!({"source":source}).to_string()))
            .unwrap()
    }

    async fn post(&self, source: &str) -> Response<Body> {
        dispatch(
            self.host.clone(),
            self.request(source, true, true),
            CancellationToken::new(),
        )
        .await
    }
}

#[tokio::test]
async fn https_is_local_bearer_only_and_follows_validated_public_redirects() {
    let png = png();
    let fixture = Fixture::new(
        vec![
            response(
                302,
                "text/html",
                Some("https://cdn.example.com/plot.png"),
                vec![],
            ),
            response(200, "IMAGE/PNG; charset=binary", None, png.clone()),
        ],
        HttpAccess::bearer(TOKEN, None).unwrap(),
    )
    .await;
    for (local, authorized, expected) in [(false, true, 403), (true, false, 401)] {
        let request = fixture.request(SOURCE, local, authorized);
        assert_eq!(
            dispatch(fixture.host.clone(), request, CancellationToken::new())
                .await
                .status(),
            expected
        );
    }
    assert_eq!(
        remote_request(fixture.host.clone(), fixture.request(SOURCE, false, true))
            .await
            .status(),
        403
    );
    assert!(fixture.public.resolved.lock().unwrap().is_empty());
    let external = Fixture::new(vec![], HttpAccess::externally_secured(None).unwrap()).await;
    assert_eq!(external.post(SOURCE).await.status(), 403);
    assert!(external.public.resolved.lock().unwrap().is_empty());

    let result = fixture.post(&format!("{SOURCE}#preview")).await;
    assert_eq!(result.status(), 200);
    assert_eq!(result.headers()["cache-control"], "no-store");
    assert_eq!(result.headers()["content-type"], "application/json");
    let json = serde_json::from_slice::<serde_json::Value>(
        &to_bytes(result.into_body(), 512).await.unwrap(),
    )
    .unwrap();
    assert_eq!(json, serde_json::json!({"base64":STANDARD.encode(png)}));
    assert_eq!(
        *fixture.public.resolved.lock().unwrap(),
        ["example.com", "cdn.example.com"]
    );
    assert_eq!(
        *fixture.public.requested.lock().unwrap(),
        [SOURCE, "https://cdn.example.com/plot.png"]
    );
}

#[tokio::test]
async fn https_rejects_private_redirects_unsupported_types_invalid_images_and_overflow() {
    let fixture = Fixture::new(
        vec![
            response(
                302,
                "text/html",
                Some("https://private.example.com/image.png"),
                vec![],
            ),
            response(200, "image/svg+xml", None, vec![]),
            response(200, "image/png", None, b"not a PNG".to_vec()),
            PageResponse {
                status: 200,
                content_type: "image/jpeg".into(),
                location: None,
                body: Box::pin(stream::iter([
                    Ok(bytes::Bytes::from(vec![0; MAX_IMAGE_BYTES])),
                    Ok(bytes::Bytes::from_static(b"x")),
                ])),
            },
        ],
        HttpAccess::bearer(TOKEN, None).unwrap(),
    )
    .await;
    for source in [
        "https://user:pass@example.com/a.png",
        "https://127.0.0.1/a.png",
        "https://example.com:8000/a.png",
    ] {
        assert_eq!(fixture.post(source).await.status(), 400);
    }
    assert!(fixture.public.resolved.lock().unwrap().is_empty());
    for status in [502, 502, 400, 502] {
        assert_eq!(fixture.post(SOURCE).await.status(), status);
    }
    assert_eq!(*fixture.public.requested.lock().unwrap(), [SOURCE; 4]);
    assert!(
        fixture
            .public
            .resolved
            .lock()
            .unwrap()
            .contains(&"private.example.com".into())
    );
}

#[tokio::test(start_paused = true)]
async fn stalled_https_reads_have_bounded_capacity_and_can_cancel_or_time_out() {
    let pending = || PageResponse {
        status: 200,
        content_type: "image/png".into(),
        location: None,
        body: Box::pin(stream::pending()),
    };
    let fixture = Fixture::new(
        vec![
            pending(),
            pending(),
            response(200, "image/png", None, png()),
        ],
        HttpAccess::bearer(TOKEN, None).unwrap(),
    )
    .await;
    let cancel = CancellationToken::new();
    let first = tokio::spawn(dispatch(
        fixture.host.clone(),
        fixture.request(SOURCE, true, true),
        cancel.clone(),
    ));
    fixture.public.entered.notified().await;
    let second = tokio::spawn(dispatch(
        fixture.host.clone(),
        fixture.request(SOURCE, true, true),
        CancellationToken::new(),
    ));
    fixture.public.entered.notified().await;
    let queued_cancel = CancellationToken::new();
    let queued = tokio::spawn(dispatch(
        fixture.host.clone(),
        fixture.request(SOURCE, true, true),
        queued_cancel.clone(),
    ));
    tokio::task::yield_now().await;
    assert!(!queued.is_finished());
    queued_cancel.cancel();
    assert_eq!(queued.await.unwrap().status(), 408);
    let next = tokio::spawn(dispatch(
        fixture.host.clone(),
        fixture.request(SOURCE, true, true),
        CancellationToken::new(),
    ));
    tokio::task::yield_now().await;
    assert!(!next.is_finished());
    assert_eq!(fixture.public.requested.lock().unwrap().len(), 2);
    cancel.cancel();
    assert_eq!(first.await.unwrap().status(), 408);
    let response = next.await.unwrap();
    assert_eq!(response.status(), 200);
    let bytes = to_bytes(response.into_body(), 512).await.unwrap();
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
        json!({"base64":STANDARD.encode(png())})
    );
    assert_eq!(second.await.unwrap().status(), 502); // Existing fetcher deadline.
    assert_eq!(fixture.host.markdown_images.slots.available_permits(), 2);
    assert_eq!(fixture.public.requested.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn desktop_session_paths_do_not_need_workspace_tools() {
    let fixture = Fixture::new(vec![], HttpAccess::bearer(TOKEN, None).unwrap()).await;
    let id = fixture.route.split('/').nth(3).unwrap();
    let conversation = fixture.host.options.manager.get(id).unwrap();
    let dir = tempfile::tempdir().unwrap();
    conversation.attach_session(dir.path().canonicalize().unwrap());
    let session = conversation.session_dir();
    fs::create_dir_all(session.join("figures")).unwrap();
    let png = png();
    let path = session.join("figures/例 1.png");
    fs::write(&path, &png).unwrap();
    for source in [
        "figures/例 1.png",
        "$SESSION/figures/例 1.png",
        path.to_str().unwrap(),
    ] {
        let response = fixture.post(source).await;
        assert_eq!(response.status(), 200);
        let body: serde_json::Value =
            serde_json::from_slice(&to_bytes(response.into_body(), 512).await.unwrap()).unwrap();
        assert_eq!(body, json!({"base64": STANDARD.encode(&png)}));
    }
    for source in [
        "$SESSION/../outside.png",
        "$SESSION//outside.png",
        "/outside.png",
        "$WORKSPACE/plot.png",
    ] {
        assert_eq!(fixture.post(source).await.status(), 400);
    }
}
