use super::*;

#[test]
fn standalone_screenshots_after_emphasized_captions_authorize_reads() {
    let reply = "Here are the screenshots.\n\n\
        **Screenshot 1:** Overview\n\n![Overview](shots/one.png)\n\n\
        *Screenshot 2:* Details\n\n![Details](shots/two.png)\n\n\
        __Screenshot 3:__ Result\n\n![Result](shots/three.png)";
    for path in ["shots/one.png", "shots/two.png", "shots/three.png"] {
        assert!(references(reply, path), "{path}");
    }
}

#[test]
fn only_plain_image_paragraphs_authorize_reads() {
    let source = "plot 1.png";
    let image = "![Plot](./plot%201.png)";
    assert!(references(
        &format!("Here are both.\r\n\r\n![A](a.png) {image}\r\n![B](b.png)"),
        source
    ));
    for text in [
        format!("`{image}`"),
        format!("```md\n\n{image}\n\n```"),
        format!("~~~md\n{image}\n~~~"),
        format!("    {image}"),
        format!("\\{image}"),
        format!("<!--\n\n{image}\n\n-->"),
        format!("<pre>\n\n{image}\n\n</pre>"),
        format!("See {image}"),
        format!("**Screenshots**\n{image}"),
        format!("_See {image}_"),
        format!("* List item\n\n{image}"),
        format!("**Caption** <!--\n\n{image}\n\n-->"),
        format!("{image}\ncaption"),
        format!("[link]({source})"),
        format!("[![]({source})](link)"),
        format!("![]({source} \"title\")"),
        format!("![]({source}&amp;x)"),
    ] {
        assert!(!references(&text, source), "{text}");
    }
}

use crate::{
    content_fetch::ContentFetcher, files::FileStore, images::ImageStore,
    service::read_test_support::*,
};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::Value;
use std::{io::Cursor, os::unix::fs::symlink};
const URL: &str = "https://example.com/image.jpg";
const CODE_URL: &str = "https://example.com/snippet.jpg";

fn pixels(format: image::ImageFormat) -> Vec<u8> {
    let mut buffer = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 3)
        .write_to(&mut buffer, format)
        .unwrap();
    buffer.into_inner()
}
struct Fixture {
    root: tempfile::TempDir,
    conversation: Arc<Conversation>,
    host: Arc<Host>,
    public: Arc<PublicFixture>,
    message: String,
    user: String,
    asset: String,
    unpublished: String,
}
impl Fixture {
    async fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().canonicalize().unwrap();
        let store = JsonConversationStore::open(path.join("records"))
            .await
            .unwrap();
        let files = FileStore::open(path.join("files")).await.unwrap();
        let mut tools = crate::tools::create_persistent_file_tools(true, files);
        tools.push(crate::tools::create_fetch_tool());
        let provider = Arc::new(NoInference);
        let manager = AgentManager::open(store, |_| (provider.clone(), tools.clone()))
            .await
            .unwrap();
        manager.attach_images(ImageStore::open(path.join("images")).await.unwrap());
        let mut options =
            ConversationOptions::new(provider.clone(), "fake", path.to_str().unwrap());
        options.tools = tools.clone();
        let conversation = manager.create(options).await.unwrap();
        conversation.attach_session(path.join("session"));
        let session = conversation.session_dir();
        fs::create_dir_all(session.join("figures")).unwrap();
        let png = pixels(image::ImageFormat::Png);
        fs::write(session.join("figures/例 1.png"), &png).unwrap();
        fs::write(path.join("plot 1.png"), &png).unwrap();
        symlink("plot 1.png", path.join("link.png")).unwrap();
        let image = manager
            .upload_image(&conversation.id, "chart".into(), png.clone())
            .await
            .unwrap();
        let unpublished = manager
            .upload_image(&conversation.id, "unused".into(), png)
            .await
            .unwrap()
            .id;
        let asset = image.id.clone();
        let message = new_id();
        let user = new_id();
        let markdown = format!(
            "_Image previews:_\n\n![Plot](./plot%201.png) ![Session]($SESSION/figures/%E4%BE%8B%201.png) ![Remote]({URL})\n![Link](link.png) ![](asset:{asset}) ![](asset:{unpublished})\n\n```markdown\n\n![Example]({CODE_URL})\n\n```"
        );
        conversation.mutate_record(|record| {
            record.configuration = Some(ConversationConfiguration::legacy());
            record.operation = serde_json::from_value(json!({"id":new_id(),"state":"completed"}))?;
            record.messages = serde_json::from_value(json!([
                {"role":"user","id":user,"text":format!("![Not authority]({URL})"),"images":[image]},
                {"role":"assistant","id":message,"text":markdown,"status":"completed","calls":[]}
            ]))?;
            Ok(())
        }).await.unwrap();
        let public = Arc::new(PublicFixture::default());
        let mut reads = MarkdownImages::new(true);
        reads.fetcher = ContentFetcher::new(public.clone(), public.clone());
        let host = Arc::new(Host {
            options: ServiceOptions {
                manager,
                provider,
                tools,
                address: "127.0.0.1:0".parse().unwrap(),
                access: HttpAccess::bearer(TOKEN, None).unwrap(),
            },
            remote: None,
            stop: CancellationToken::new(),
            handlers: Default::default(),
            mutations: Arc::new(tokio::sync::Semaphore::new(0)),
            investigations: Arc::new(tokio::sync::Semaphore::new(2)),
            markdown_images: reads,
        });
        Self {
            root,
            conversation,
            host,
            public,
            message,
            user,
            asset,
            unpublished,
        }
    }
    fn request(&self, method: &str, action: &str, input: Value) -> Request<Body> {
        Request::builder()
            .method(method)
            .uri(format!(
                "/v1/conversations/{}/{action}",
                self.conversation.id
            ))
            .header("content-type", "application/json")
            .body(Body::from(input.to_string()))
            .unwrap()
    }
    fn input(&self, source: &str, meta: bool) -> Value {
        json!({"messageID":self.message,"source":source,"metadataOnly":meta})
    }
    async fn remote(&self, method: &str, action: &str, input: Value, expected: u16) -> Value {
        let r = remote_request(self.host.clone(), self.request(method, action, input)).await;
        let status = r.status();
        let body: Value =
            serde_json::from_slice(&to_bytes(r.into_body(), 1024 * 1024).await.unwrap()).unwrap();
        assert_eq!(status, expected, "{method} {action}: {body}");
        body
    }
    async fn post(&self, source: &str, meta: bool, expected: u16) -> Value {
        self.remote("POST", "message-image", self.input(source, meta), expected)
            .await
    }
}

#[tokio::test]
async fn paired_reads_bind_to_persisted_reply_and_current_tool_permissions() {
    let f = Fixture::new().await;
    let before = f.conversation.record();
    for (message, source) in [
        (&f.user, URL),
        (&new_id(), URL),
        (&f.message, CODE_URL),
        (&f.message, "records/secret.png"),
    ] {
        let mut body = f.input(source, false);
        body["messageID"] = json!(message);
        f.remote("POST", "message-image", body, 404).await;
    }
    assert_eq!(f.post(URL, true, 200).await, json!({}));
    assert!(f.public.resolved.lock().unwrap().is_empty());
    assert!(f.public.requested.lock().unwrap().is_empty());
    let jpeg = pixels(image::ImageFormat::Jpeg);
    f.public
        .responses
        .lock()
        .unwrap()
        .push_back(response(200, "image/jpeg", None, jpeg.clone()));
    assert_eq!(
        f.post(URL, false, 200).await,
        json!({"mediaType":"image/jpeg","width":2,"height":3,"data":STANDARD.encode(jpeg)})
    );
    assert_eq!(
        f.post("plot 1.png", true, 200).await,
        json!({"width":2,"height":3})
    );
    assert_eq!(
        f.post("plot 1.png", false, 200).await,
        json!({"mediaType":"image/png","width":2,"height":3,"data":STANDARD.encode(fs::read(f.root.path().join("plot 1.png")).unwrap())})
    );
    assert_eq!(
        f.post("$SESSION/figures/例 1.png", true, 200).await,
        json!({"width":2,"height":3})
    );
    assert_eq!(
        f.post("$SESSION/figures/例 1.png", false, 200).await,
        json!({"mediaType":"image/png","width":2,"height":3,"data":STANDARD.encode(pixels(image::ImageFormat::Png))})
    );
    f.post("$SESSION/other.png", false, 404).await;
    f.post("link.png", false, 400).await;
    assert_eq!(f.conversation.record(), before);
    f.conversation
        .update_disabled_tools(vec!["read_file".into(), "fetch_content".into()])
        .await
        .unwrap();
    for meta in [false, true] {
        f.post(URL, meta, 404).await;
        f.post("plot 1.png", meta, 404).await;
        f.post("$SESSION/figures/例 1.png", meta, 404).await;
    }
    assert_eq!(*f.public.requested.lock().unwrap(), [URL]);
}

#[tokio::test]
async fn paired_managed_download_requires_public_ownership_not_markdown_or_a_reservation() {
    let f = Fixture::new().await;
    let managed = format!("images/{}", f.asset);
    let data = STANDARD.encode(pixels(image::ImageFormat::Png));
    assert_eq!(
        f.remote("GET", &managed, Value::Null, 200).await,
        json!({"mediaType":"image/png","data":data})
    );
    let src = format!("asset:{}", f.asset);
    assert_eq!(f.post(&src, true, 200).await, json!({"width":2,"height":3}));
    assert_eq!(
        f.post(&src, false, 200).await,
        json!({"mediaType":"image/png","data":data,"width":2,"height":3})
    );
    f.remote(
        "GET",
        &format!("images/{}", f.unpublished),
        Value::Null,
        404,
    )
    .await;
    for meta in [true, false] {
        f.post(&format!("asset:{}", f.unpublished), meta, 404).await;
    }
    for (method, path) in [
        ("DELETE", managed.as_str()),
        ("GET", &format!("{managed}?preview=1")),
        ("POST", "markdown-image"),
        ("GET", "message-image"),
        ("POST", "message-image/extra"),
    ] {
        f.remote(method, path, Value::Null, 403).await;
    }
}

#[tokio::test]
async fn ordinary_http_requires_bearer_and_a_strict_object() {
    let mut f = Fixture::new().await;
    for (token, status) in [(false, 401), (true, 200)] {
        let mut req = f.request("POST", "message-image", f.input(URL, true));
        if token {
            req.headers_mut()
                .insert("Authorization", format!("Bearer {TOKEN}").parse().unwrap());
        }
        assert_eq!(
            dispatch(f.host.clone(), req, CancellationToken::new())
                .await
                .status(),
            status
        );
    }
    f.remote("POST", "message-image", json!([f.message, URL, true]), 400)
        .await;
    Arc::get_mut(&mut f.host).unwrap().options.access =
        HttpAccess::externally_secured(None).unwrap();
    assert_eq!(
        dispatch(
            f.host.clone(),
            f.request("POST", "message-image", f.input(URL, true)),
            CancellationToken::new()
        )
        .await
        .status(),
        403
    );
    assert!(f.public.resolved.lock().unwrap().is_empty());
}

#[test]
fn paired_paths_decode_once_and_never_grant_a_different_source_type() {
    assert!(references(
        "![]($SESSION/%E4%BE%8B+%20photo.png)",
        "$SESSION/例+ photo.png"
    ));
    assert!(references("![](/work/%E4%BE%8B.png)", "/work/例.png"));
    for (reply, source) in [
        ("![](%2Fwork/plot.png)", "/work/plot.png"),
        ("![]($SESSION/%2E%2E/plot.png)", "$SESSION/../plot.png"),
        (
            "![](https%3A//example.com/plot.png)",
            "https://example.com/plot.png",
        ),
        ("![](asset%3Aabc)", "asset:abc"),
        ("![](plot%25201.png)", "plot 1.png"),
        ("![](%XX.png)", "%XX.png"),
    ] {
        assert!(!references(reply, source), "{reply}");
    }
}

#[tokio::test]
async fn queued_paired_read_rechecks_permissions_after_response_capacity_frees() {
    let f = Fixture::new().await;
    let request = || f.request("POST", "message-image", f.input("plot 1.png", false));
    let first = remote_request(f.host.clone(), request()).await;
    let second = remote_request(f.host.clone(), request()).await;
    assert_eq!(first.status(), 200);
    assert_eq!(second.status(), 200);
    let queued = tokio::spawn(remote_request(f.host.clone(), request()));
    tokio::task::yield_now().await;
    assert!(!queued.is_finished());
    f.conversation
        .update_disabled_tools(vec!["read_file".into()])
        .await
        .unwrap();
    drop(first);
    assert_eq!(queued.await.unwrap().status(), 404);
}
