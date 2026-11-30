use super::{super::*, *};
use crate::content_fetch::{PageResponse, PageTransport, Resolver};
use futures_util::stream::{self, BoxStream};
use std::{collections::VecDeque, io::Cursor, sync::Mutex};

const TOKEN: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const SOURCE: &str = "https://example.com/plot.png";

#[derive(Default)]
struct PublicFixture {
    resolved: Mutex<Vec<String>>,
    requested: Mutex<Vec<String>>,
    responses: Mutex<VecDeque<PageResponse>>,
    entered: tokio::sync::Notify,
}

#[async_trait::async_trait]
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

#[async_trait::async_trait]
impl PageTransport for PublicFixture {
    async fn get(
        &self,
        url: &reqwest::Url,
        addresses: &[SocketAddr],
        _: CancellationToken,
    ) -> Result<PageResponse> {
        assert_eq!(url.scheme(), "https");
        assert_eq!(addresses, ["1.1.1.1:443".parse().unwrap()]);
        self.requested.lock().unwrap().push(url.to_string());
        self.entered.notify_one();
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

struct NoInference;
impl ChatProvider for NoInference {
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("image reads must not invoke the model")
    }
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
            .create(ConversationOptions::new(
                provider.clone(),
                "fake",
                "/unused",
            ))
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
    let mut png = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(1, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let png = png.into_inner();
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
        vec![pending(), pending()],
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
    assert_eq!(fixture.post(SOURCE).await.status(), 503);
    cancel.cancel();
    assert_eq!(first.await.unwrap().status(), 408);
    assert_eq!(second.await.unwrap().status(), 502); // Existing fetcher deadline.
    assert!(fixture.host.markdown_images.admit().is_ok());
    assert_eq!(fixture.public.requested.lock().unwrap().len(), 2);
}
