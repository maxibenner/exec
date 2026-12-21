use super::{super::*, *};
use crate::{
    content_fetch::{ContentFetcher, PageResponse},
    files::FileStore,
    service::read_test_support::*,
};
use futures_util::stream;
use serde_json::Value;
use std::{io::Cursor, os::unix::fs::symlink};
use tokio::sync::Semaphore;

const URL: &str = "https://example.com/observations?region=one";
const HTML: &str = "<p>Static chart</p>";
fn entry(name: &str, kind: &str, source: &str) -> Value {
    json!({"name":name,"kind":kind,"source":source})
}
fn publication(sources: Value) -> [Value; 2] {
    let rev = crate::tools::revision(HTML.as_bytes());
    [
        json!({"role":"assistant","id":new_id(),"text":"","status":"completed","calls":[{
        "id":"publish","name":"show_file","arguments":{"path":"plot.html","revision":rev,"title":"Plot","summary":"Shown","sources":sources}}]}),
        json!({"role":"tool","id":new_id(),"callID":"publish","text":"Shown","outcome":"completed","details":{
         "type":"html","version":1,"name":"plot.html","revision":rev,"source":HTML}}),
    ]
}

#[test]
fn publication_uuid_selects_its_own_settled_batch_even_when_call_ids_repeat() {
    let [a, r] = publication(json!([entry("x", "text", "one.txt")]));
    let [mut b, s] = publication(json!([entry("x", "text", "two.txt")]));
    // The target may be the second result in a multi-call assistant response.
    b["calls"]
        .as_array_mut()
        .unwrap()
        .insert(0, json!({"id":"other","name":"other","arguments":{}}));
    let history = json!([a,r,b,{"role":"tool","id":new_id(),"callID":"other","text":"OK","outcome":"completed"},s]);
    let resolve = |history: Value, id: &str| {
        published_source(
            &serde_json::from_value::<Vec<Message>>(history).unwrap(),
            id,
            "x",
        )
        .map(|s| s.source)
    };
    let first = r["id"].as_str().unwrap();
    let second = s["id"].as_str().unwrap();
    assert_eq!(resolve(history.clone(), first).as_deref(), Some("one.txt"));
    assert_eq!(resolve(history.clone(), second).as_deref(), Some("two.txt"));
    for (pointer, value) in [
        ("/2/status", json!("streaming")),
        ("/2/calls/1/name", json!("show_html")),
        ("/2/calls/1/arguments/path", json!("other.html")),
        ("/4/callID", json!("other")),
        ("/4/outcome", json!("denied")),
        ("/4/details/type", json!("svg")),
        ("/4/details/version", json!(2)),
        ("/4/details/source", json!("<p>Wrong</p>")),
        ("/4/text", json!("Wrong summary")),
        ("/4/details", Value::Null),
    ] {
        let mut forged = history.clone();
        *forged.pointer_mut(pointer).unwrap() = value;
        assert_eq!(resolve(forged, second), None, "{pointer}");
    }
}

#[test]
fn publication_uuid_ignores_ascii_case_but_must_be_unambiguous() {
    let target = "abcdef01-2345-4678-9abc-0123456789ab";
    let other = "ba654321-ba98-4765-9fed-cba987654321";
    let [mut call, mut result] = publication(json!([entry("x", "text", "one.txt")]));
    call["id"] = json!(other);
    result["id"] = json!(target.to_ascii_uppercase());
    let resolve = |user_id: &str, requested: &str| {
        let history = json!([{"role":"user","id":user_id,"text":"plot"},call,result]);
        let messages: Vec<Message> = serde_json::from_value(history).unwrap();
        published_source(&messages, requested, "x").map(|s| s.source)
    };
    // A historic collision on a different UUID must not disable this publication.
    assert_eq!(
        resolve(&other.to_ascii_uppercase(), target).as_deref(),
        Some("one.txt")
    );
    // Even an exact publication spelling loses authority if another role matches.
    assert_eq!(resolve(target, &target.to_ascii_uppercase()), None);
}

struct Fixture {
    temp: tempfile::TempDir,
    conversation: Arc<Conversation>,
    host: Arc<Host>,
    public: Arc<PublicFixture>,
    publication: String,
    endpoint: &'static str,
}
impl Fixture {
    async fn new(sources: Value, host_workspace: bool, reader_workspace: bool) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap(); // macOS /var is a symlink.
        let files = FileStore::open(root.join("session")).await.unwrap();
        let mut tools = crate::tools::create_persistent_file_tools(reader_workspace, files.clone());
        tools.extend(crate::tools::create_html_tools(files));
        tools.push(crate::tools::create_fetch_tool());
        let provider = Arc::new(NoInference);
        let mut options =
            ConversationOptions::new(provider.clone(), "fake", root.to_str().unwrap());
        options.tools = tools.clone();
        let manager = Arc::new(AgentManager::default());
        let conversation = manager.create(options).await.unwrap();
        let [call, result] = publication(sources);
        let publication = result["id"].as_str().unwrap().to_owned();
        conversation.mutate_record(move |record| {
            let file = new_id();
            record.configuration = Some(ConversationConfiguration::legacy());
            record.operation = serde_json::from_value(json!({"id":new_id(),"state":"completed"}))?;
            record.resources = serde_json::from_value(json!([{"id":file,"kind":"file","callID":"edit"}]))?;
            record.messages = serde_json::from_value(json!([
                {"role":"user","id":new_id(),"text":"plot"},
                {"role":"assistant","id":new_id(),"text":"","status":"completed","calls":[{"id":"edit","name":"edit_file","arguments":{"scope":"session","path":"plot.html"}}]},
                {"role":"tool","id":new_id(),"text":"Saved","outcome":"completed","callID":"edit","details":{"type":"session_file","name":"plot.html","revision":crate::tools::revision(HTML.as_bytes()),"fileId":file}},
                call,result]))?;
            Ok(())
        }).await.unwrap();
        let public = Arc::new(PublicFixture::default());
        let mut reads = MarkdownImages::new(host_workspace);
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
            mutations: Arc::new(Semaphore::new(0)),
            investigations: tokio::sync::Semaphore::new(2),
            markdown_images: reads,
        });
        Self {
            temp,
            conversation,
            host,
            public,
            publication,
            endpoint: "illustration-source",
        }
    }
    fn input(&self, name: &str) -> Value {
        json!({"publicationID":self.publication,"name":name})
    }
    fn request(&self, input: Value) -> Request<Body> {
        Request::builder()
            .method("POST")
            .uri(format!(
                "/v1/conversations/{}/{}",
                self.conversation.id, self.endpoint
            ))
            .header("Content-Type", "application/json")
            .header("Authorization", format!("Bearer {TOKEN}"))
            .extension(LoopbackPeer)
            .body(Body::from(input.to_string()))
            .unwrap()
    }
    async fn post(&self, input: Value) -> Response<Body> {
        dispatch(
            self.host.clone(),
            self.request(input),
            CancellationToken::new(),
        )
        .await
    }
    async fn get(&self, name: &str) -> Response<Body> {
        self.post(self.input(name)).await
    }
    fn queue(&self, r: PageResponse) {
        self.public.responses.lock().unwrap().push_back(r);
    }
}
async fn value(r: Response<Body>) -> Value {
    assert_eq!(r.status(), 200);
    assert_eq!(r.headers()["cache-control"], "no-store");
    assert_eq!(r.headers()["content-type"], "application/json");
    serde_json::from_slice(
        &to_bytes(r.into_body(), 4 * 1024 * 1024 + 128)
            .await
            .unwrap(),
    )
    .unwrap()
}

#[tokio::test]
async fn only_local_bearer_and_exact_message_key_pair_can_trigger_io() {
    for (kind, endpoint) in [
        ("script", "illustration-source"),
        ("stream", "illustration-stream"),
    ] {
        let mut f = Fixture::new(json!([entry("x", kind, URL)]), false, false).await;
        f.endpoint = endpoint;
        assert_access_boundary(f).await;
    }
}
async fn assert_access_boundary(mut f: Fixture) {
    for (remove_local, remove_auth, browser, expected) in [
        (true, false, false, 403),
        (false, true, false, 401),
        (false, false, true, 403),
    ] {
        let mut req = f.request(f.input("x"));
        if remove_local {
            req.extensions_mut().remove::<LoopbackPeer>();
        }
        if remove_auth {
            req.headers_mut().remove("Authorization");
        }
        if browser {
            req.headers_mut()
                .insert("Origin", "https://example.com".parse().unwrap());
        }
        assert_eq!(
            dispatch(f.host.clone(), req, CancellationToken::new())
                .await
                .status(),
            expected
        );
    }
    assert_eq!(
        remote_request(f.host.clone(), f.request(f.input("x")))
            .await
            .status(),
        403
    );
    let mut injected = f.input("x");
    injected["source"] = json!(URL);
    for input in [
        injected,
        json!([f.publication, "x"]),
        json!({"name":"x","publicationID":"publish"}),
    ] {
        assert_eq!(f.post(input).await.status(), 400);
    }
    assert_eq!(f.get(URL).await.status(), 404);
    assert_eq!(
        f.post(json!({"name":"x","publicationID":new_id()}))
            .await
            .status(),
        404
    );
    let mut options = ConversationOptions::new(Arc::new(NoInference), "fake", "/unused");
    options.tools = f.host.options.tools.clone();
    let other = f.host.options.manager.create(options).await.unwrap();
    let mut request = f.request(f.input("x"));
    *request.uri_mut() = format!("/v1/conversations/{}/{}", other.id, f.endpoint)
        .parse()
        .unwrap();
    assert_eq!(
        dispatch(f.host.clone(), request, CancellationToken::new())
            .await
            .status(),
        404
    );
    for disabled in ["show_file", "fetch_content"] {
        f.conversation
            .update_disabled_tools(vec![disabled.into()])
            .await
            .unwrap();
        assert_eq!(f.get("x").await.status(), 404);
    }
    f.conversation.update_disabled_tools(vec![]).await.unwrap();
    Arc::get_mut(&mut f.host).unwrap().options.access =
        HttpAccess::externally_secured(None).unwrap();
    assert_eq!(f.get("x").await.status(), 403);
    assert!(f.public.resolved.lock().unwrap().is_empty());
}

#[tokio::test]
async fn exact_public_get_no_redirects_private_dns_active_media_or_oversized_downloads() {
    let f = Fixture::new(
        json!([
            entry("x", "text", URL),
            entry("img", "image", URL),
            entry("mixed", "text", "https://private.example.com/a")
        ]),
        false,
        false,
    )
    .await;
    let before = f.conversation.record();
    assert_eq!(f.get("mixed").await.status(), 502);
    assert!(f.public.requested.lock().unwrap().is_empty());
    for target in [
        "/other",
        "https://cdn.example.com/other",
        "https://127.0.0.1/",
        "https://user@example.com/",
    ] {
        f.queue(response(302, "text/plain", Some(target), vec![]));
        assert_eq!(f.get("x").await.status(), 502);
    }
    f.queue(response(401, "text/plain", None, b"private".to_vec()));
    assert_eq!(f.get("x").await.status(), 502);
    for mime in [
        "text/html",
        "text/javascript",
        "application/javascript",
        "application/octet-stream",
        "",
    ] {
        f.queue(response(200, mime, None, b"not source data".to_vec()));
        assert_eq!(f.get("x").await.status(), 502);
    }
    for (key, mime, limit) in [
        ("x", "text/plain", SOURCE_TEXT_LIMIT),
        ("img", "image/png", SOURCE_IMAGE_LIMIT),
    ] {
        let mut r = response(200, mime, None, vec![]);
        r.body = Box::pin(stream::iter([
            Ok(vec![b'x'; limit].into()),
            Ok(vec![b'x'].into()),
        ]));
        f.queue(r);
        assert_eq!(f.get(key).await.status(), 502);
    }
    f.queue(response(
        200,
        "application/json",
        None,
        b"[not JSON]".to_vec(),
    ));
    assert_eq!(f.get("x").await.status(), 400);
    f.queue(response(200, "text/plain", None, vec![255]));
    assert_eq!(f.get("x").await.status(), 400);
    let raw = "  {\"observations\": [1, 2]}\n";
    f.queue(response(
        200,
        "APPLICATION/JSON; charset=utf-8",
        None,
        raw.as_bytes().to_vec(),
    ));
    assert_eq!(value(f.get("x").await).await, json!({"value":raw}));
    let mut out = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 2)
        .write_to(&mut out, image::ImageFormat::Jpeg)
        .unwrap();
    let jpeg = out.into_inner();
    f.queue(response(200, "image/png", None, jpeg.clone()));
    assert_eq!(f.get("img").await.status(), 400);
    f.queue(response(200, "image/jpeg", None, jpeg.clone()));
    assert_eq!(
        value(f.get("img").await).await,
        json!({"value":format!("data:image/jpeg;base64,{}",STANDARD.encode(jpeg))})
    );
    assert!(f.public.requested.lock().unwrap().iter().all(|u| u == URL));
    assert!(
        f.public
            .resolved
            .lock()
            .unwrap()
            .iter()
            .skip(1)
            .all(|s| s == "example.com")
    );
    assert_eq!(f.conversation.record(), before);
}

#[tokio::test]
async fn remote_scripts_require_javascript_mime_bounded_utf8_and_exact_pinned_bytes() {
    // No .js suffix needed on HTTPS. Do not normalize BOM, line endings or non-ASCII text.
    let raw = "\u{feff}window.chart = 'café';\r\n";
    let mut pinned = entry("chart", "script", URL);
    pinned["sha256"] = json!(crate::tools::revision(raw.as_bytes()));
    let f = Fixture::new(json!([pinned, entry("free", "script", URL)]), false, false).await;
    assert!(f.public.resolved.lock().unwrap().is_empty());
    for mime in ["text/javascript", "APPLICATION/JAVASCRIPT; charset=utf-8"] {
        f.queue(response(200, mime, None, raw.as_bytes().into()));
        assert_eq!(value(f.get("chart").await).await, json!({"value":raw}));
    }
    f.queue(response(
        200,
        "text/javascript",
        None,
        raw.replace("\r\n", "\n").into_bytes(),
    ));
    assert_eq!(f.get("chart").await.status(), 400);
    for mime in [
        "text/plain",
        "text/html",
        "application/x-javascript",
        "application/octet-stream",
        "",
    ] {
        f.queue(response(200, mime, None, raw.as_bytes().into()));
        assert_eq!(f.get("free").await.status(), 502, "{mime}");
    }
    for bytes in [vec![], b" \t\r\n".to_vec(), vec![255], b"ok\0bad".to_vec()] {
        f.queue(response(200, "text/javascript", None, bytes));
        assert_eq!(f.get("free").await.status(), 400);
    }
    let limit = "x".repeat(4 * 1024 * 1024);
    f.queue(response(
        200,
        "text/javascript",
        None,
        limit.as_bytes().into(),
    ));
    assert_eq!(value(f.get("free").await).await, json!({"value":limit}));
    let mut over = response(200, "text/javascript", None, vec![]);
    over.body = Box::pin(stream::iter([
        Ok(limit.into_bytes().into()),
        Ok(vec![b'x'].into()),
    ]));
    f.queue(over);
    assert_eq!(f.get("free").await.status(), 502);
    f.queue(response(302, "text/javascript", Some("/other.js"), vec![]));
    assert_eq!(f.get("free").await.status(), 502);
    assert!(f.public.requested.lock().unwrap().iter().all(|u| u == URL));
}

#[tokio::test]
async fn workspace_scripts_use_the_same_pin_and_safe_bounded_reader() {
    let raw = b"window.chart = {};\n";
    let mut pinned = entry("chart", "script", "vendor/chart.js");
    pinned["sha256"] = json!(crate::tools::revision(raw));
    let f = Fixture::new(
        json!([pinned, entry("free", "script", "vendor/chart.js")]),
        true,
        true,
    )
    .await;
    let vendor = f.temp.path().join("vendor");
    fs::create_dir(&vendor).unwrap();
    let path = vendor.join("chart.js");
    fs::write(&path, raw).unwrap();
    assert_eq!(
        value(f.get("chart").await).await,
        json!({"value":"window.chart = {};\n"})
    );
    fs::write(&path, b"window.chart = 2;").unwrap();
    assert_eq!(f.get("chart").await.status(), 400);
    fs::write(&path, vec![b'x'; SOURCE_SCRIPT_LIMIT + 1]).unwrap();
    assert_eq!(f.get("free").await.status(), 400);
    let outside = tempfile::tempdir().unwrap();
    fs::write(outside.path().join("chart.js"), raw).unwrap();
    fs::remove_dir_all(&vendor).unwrap();
    symlink(outside.path(), &vendor).unwrap();
    assert_eq!(f.get("chart").await.status(), 400);
}

#[tokio::test]
async fn workspace_requires_opt_in_enabled_workspace_reader_regular_files_and_bounded_data() {
    let manifest = json!([
        entry("data", "text", "data.csv"),
        entry("img", "image", "image.png"),
        entry("active", "text", "script.js"),
        entry("inner", "text", "dir/data.csv")
    ]);
    let f = Fixture::new(manifest.clone(), true, true).await;
    let path = f.temp.path().join("data.csv");
    let limit = "x".repeat(4 * 1024 * 1024);
    fs::write(&path, &limit).unwrap();
    assert_eq!(value(f.get("data").await).await, json!({"value":limit}));
    fs::write(&path, "x".repeat(SOURCE_TEXT_LIMIT + 1)).unwrap();
    assert_eq!(f.get("data").await.status(), 400);
    fs::write(f.temp.path().join("script.js"), "1").unwrap();
    assert_eq!(f.get("active").await.status(), 400);
    fs::write(f.temp.path().join("image.png"), "not an image").unwrap();
    assert_eq!(f.get("img").await.status(), 400);
    let mut png = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(1, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let image_path = f.temp.path().join("image.png");
    fs::write(&image_path, png.get_ref()).unwrap();
    assert_eq!(
        value(f.get("img").await).await,
        json!({"value":format!("data:image/png;base64,{}", STANDARD.encode(png.get_ref()))})
    );
    fs::OpenOptions::new()
        .write(true)
        .open(image_path)
        .unwrap()
        .set_len((SOURCE_IMAGE_LIMIT + 1) as u64)
        .unwrap();
    assert_eq!(f.get("img").await.status(), 400);
    let outside = tempfile::tempdir().unwrap();
    fs::write(outside.path().join("data.csv"), "outside").unwrap();
    fs::remove_file(&path).unwrap();
    symlink(outside.path().join("data.csv"), &path).unwrap();
    symlink(outside.path(), f.temp.path().join("dir")).unwrap();
    assert_eq!(f.get("data").await.status(), 400);
    assert_eq!(f.get("inner").await.status(), 400);
    f.conversation
        .update_disabled_tools(vec!["read_file".into()])
        .await
        .unwrap();
    assert_eq!(f.get("data").await.status(), 404);
    for (host, reader, status) in [(false, true, 400), (true, false, 404)] {
        let no = Fixture::new(manifest.clone(), host, reader).await;
        fs::write(no.temp.path().join("data.csv"), "contents").unwrap();
        assert_eq!(no.get("data").await.status(), status);
    }
}

#[tokio::test(start_paused = true)]
async fn stalled_read_cancels_times_out_and_shares_markdown_capacity() {
    let f = Fixture::new(json!([entry("x", "text", URL)]), false, false).await;
    let markdown_permit = f.host.markdown_images.admit().unwrap();
    for cancel_read in [true, false] {
        f.queue(PageResponse {
            status: 200,
            content_type: "text/plain".into(),
            location: None,
            body: Box::pin(stream::pending()),
        });
        let cancel = CancellationToken::new();
        let job = tokio::spawn(dispatch(
            f.host.clone(),
            f.request(f.input("x")),
            cancel.clone(),
        ));
        f.public.entered.notified().await;
        assert_eq!(f.get("x").await.status(), 503);
        if cancel_read {
            cancel.cancel();
        }
        let status = job.await.unwrap().status();
        assert_eq!(status, 408);
    }
    // A successful response retains the slot until its bounded JSON body drops.
    f.queue(response(200, "text/plain", None, b"ok".to_vec()));
    let r = f.get("x").await;
    assert_eq!(r.status(), 200);
    assert_eq!(f.get("x").await.status(), 503);
    drop(r);
    assert!(f.host.markdown_images.admit().is_ok());
    drop(markdown_permit);
}

mod live_stream;
mod paired_image;

#[tokio::test]
async fn full_size_published_images_pass_local_and_https_reads_only() {
    const SIZE: usize = 64 * 1024 * 1024;
    let f = Fixture::new(
        json!([
            entry("local", "image", "chart.jpg"),
            entry("web", "image", URL)
        ]),
        true,
        true,
    )
    .await;
    let mut jpeg = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(1, 1)
        .write_to(&mut jpeg, image::ImageFormat::Jpeg)
        .unwrap();
    // Padding after EOI exercises the byte boundary without a large pixel allocation.
    let mut bytes = jpeg.into_inner();
    bytes.resize(SIZE, 0);
    assert!(crate::images::validate_image(&bytes).is_err());
    fs::write(f.temp.path().join("chart.jpg"), &bytes).unwrap();
    f.queue(response(200, "image/jpeg", None, bytes));
    for key in ["web", "local"] {
        let r = f.get(key).await;
        assert_eq!(r.status(), 200);
        assert_eq!(
            r.headers()["content-length"]
                .to_str()
                .unwrap()
                .parse::<usize>()
                .unwrap(),
            SIZE.div_ceil(3) * 4 + br#"{"value":"data:image/jpeg;base64,"}"#.len()
        );
    }
}

#[tokio::test]
async fn attachment_needs_only_show_file_and_must_be_consumed() {
    let f = Fixture::new(json!([]), false, false).await;
    let manager = &f.host.options.manager;
    manager.attach_images(
        crate::images::ImageStore::open(f.temp.path().join("images"))
            .await
            .unwrap(),
    );
    let mut png = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(1, 1)
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let image = manager
        .upload_image(
            &f.conversation.id,
            "photo.png".into(),
            png.get_ref().clone(),
        )
        .await
        .unwrap();
    let asset = format!("asset:{}", image.id);
    f.conversation
        .mutate_record(move |record| {
            record.workspace.clear();
            let Message::Assistant { calls, .. } = &mut record.messages[3] else {
                panic!()
            };
            calls[0].arguments.insert(
                "sources".into(),
                json!([{"name":"photo","kind":"image","source":asset,"refresh":false}]),
            );
            Ok(())
        })
        .await
        .unwrap();
    f.conversation
        .update_disabled_tools(vec!["fetch_content".into(), "read_file".into()])
        .await
        .unwrap();
    assert_eq!(f.get("photo").await.status(), 400);
    f.conversation
        .mutate_record(move |record| {
            let Message::User { images, .. } = &mut record.messages[0] else {
                panic!()
            };
            images.push(image);
            Ok(())
        })
        .await
        .unwrap();
    assert_eq!(
        value(f.get("photo").await).await,
        json!({"value":format!("data:image/png;base64,{}",STANDARD.encode(png.get_ref()))})
    );
    assert!(f.public.requested.lock().unwrap().is_empty());
    f.conversation
        .update_disabled_tools(vec!["show_file".into()])
        .await
        .unwrap();
    assert_eq!(f.get("photo").await.status(), 404);
}
