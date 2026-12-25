use super::*;
use reqwest::{Client, Url};

fn show(id: &str, args: Value) -> ProviderEvent {
    ProviderEvent::ToolCall(ToolCall {
        id: id.into(),
        name: "show_file".into(),
        arguments: args.as_object().unwrap().clone(),
    })
}

fn message<'a>(snapshot: &'a ConversationSnapshot, call: &str) -> &'a str {
    snapshot
        .messages
        .iter()
        .find(|m| matches!(m, Message::Tool { call_id, .. } if call_id == call))
        .unwrap()
        .id()
}

async fn open(client: &AgentClient, snapshot: &ConversationSnapshot, call: &str) -> Url {
    let body = json!({"messageId":message(snapshot,call)});
    let result = client
        .call(
            "POST",
            &format!("/v1/conversations/{}/site", snapshot.id),
            Some(body),
        )
        .await
        .unwrap();
    Url::parse(result["url"].as_str().unwrap()).unwrap()
}

#[tokio::test]
async fn desktop_sites_are_live_isolated_and_revoked_with_the_publication() {
    let fixture = setup(
        FakeProvider::new(vec![
            response(vec![
                show(
                    "deck",
                    json!({"mode":"show","path":"deck/sub/été #1.html","root":"deck","preferred_height":820,"width":null,"height":null}),
                ),
                show(
                    "other",
                    json!({"path":"deck/sub/été #1.html","root":null,"preferred_height":null}),
                ),
                show("web", json!({"path":"https://example.org/a?x=3#top"})),
                show(
                    "invalid",
                    json!({"path":"deck/sub/été #1.html","root":"unrelated"}),
                ),
                ProviderEvent::Done,
            ]),
            answer(),
        ]),
        vec![exec_agent::tools::create_show_file_tool(true)],
    )
    .await;
    let root = fixture.root.path().canonicalize().unwrap();
    fs::create_dir_all(root.join("deck/sub")).unwrap();
    fs::create_dir(root.join("unrelated")).unwrap();
    let page = root.join("deck/sub/été #1.html");
    fs::write(&page, "x".repeat(300 * 1024)).unwrap();
    fs::write(root.join("deck/chart.mjs"), "export default 42").unwrap();
    let client = &fixture.client;
    let c = client
        .create_with_settings("fake", root.to_str().unwrap(), SessionSettings::default())
        .await
        .unwrap();
    client.submit(&c.id, "show").await.unwrap();
    let shown = terminal(client, &c.id).await;
    assert_eq!(
        tool_result(&shown, "deck", ToolOutcome::Completed).1,
        json!({"type":"site","path":page,"root":root.join("deck"),"preferredHeight":820})
    );
    assert_eq!(
        tool_result(&shown, "web", ToolOutcome::Completed).1,
        json!({"type":"site","path":"https://example.org/a?x=3#top","root":null,"preferredHeight":null})
    );
    tool_result(&shown, "invalid", ToolOutcome::Failed);
    let url = open(client, &shown, "deck").await;
    assert_eq!(url.path(), "/sub/%C3%A9t%C3%A9%20%231.html");
    assert_eq!(url.host_str(), Some("127.0.0.1"));
    assert_ne!(url.port(), Some(fixture.service.address.port()));
    assert_eq!(open(client, &shown, "deck").await, url);
    let other = open(client, &shown, "other").await;
    assert_ne!(other.origin(), url.origin());
    let browser = Client::builder().no_proxy().build().unwrap();
    let document = browser.get(url.clone()).send().await.unwrap();
    assert_eq!(
        document.headers()["cross-origin-resource-policy"],
        "same-origin"
    );
    assert_eq!(document.bytes().await.unwrap().len(), 300 * 1024);
    fs::write(&page, "changed").unwrap();
    assert_eq!(
        browser
            .get(url.clone())
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "changed"
    );
    let module = browser
        .get(url.join("../chart.mjs?v=1").unwrap())
        .send()
        .await
        .unwrap();
    assert_eq!(module.headers()["content-type"], "text/javascript");
    assert_eq!(
        browser
            .get(other.join("/chart.mjs").unwrap())
            .send()
            .await
            .unwrap()
            .status(),
        404
    );
    let route = format!("/v1/conversations/{}/site", c.id);
    for id in [
        shown.messages[0].id(),
        message(&shown, "invalid"),
        message(&shown, "web"),
    ] {
        assert_eq!(
            client
                .call("POST", &route, Some(json!({"messageId":id})))
                .await
                .unwrap_err(),
            Error::Api(404)
        );
    }
    client
        .call(
            "POST",
            &format!("/v1/conversations/{}/clear", c.id),
            Some(json!({})),
        )
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while browser.get(url.clone()).send().await.is_ok() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    fixture.service.close().await.unwrap();
}

#[tokio::test]
async fn paired_site_reads_have_a_raw_bounded_body_and_conversation_authority() {
    let fixture = setup(
        FakeProvider::new(vec![
            response(vec![
                show("show", json!({"path":"deck"})),
                ProviderEvent::Done,
            ]),
            answer(),
        ]),
        vec![exec_agent::tools::create_show_file_tool(true)],
    )
    .await;
    let root = fixture.root.path();
    fs::create_dir_all(root.join("deck/slides")).unwrap();
    fs::write(root.join("deck/index.html"), "entry").unwrap();
    fs::write(root.join("deck/slides/1 + 2.webp"), [0, 0xff, 10, 0, 42]).unwrap();
    fs::write(root.join("private"), "secret").unwrap();
    symlink(root.join("private"), root.join("deck/link")).unwrap();
    symlink(root, root.join("deck/out")).unwrap();
    let client = &fixture.client;
    let c = client
        .create_with_settings("fake", root.to_str().unwrap(), SessionSettings::default())
        .await
        .unwrap();
    let other = client.create("fake", root.to_str().unwrap()).await.unwrap();
    client.submit(&c.id, "show").await.unwrap();
    let shown = terminal(client, &c.id).await;
    let http = Client::builder().no_proxy().build().unwrap();
    let request = |cid: &str, path: Option<&str>, offset: u64, length: u32| {
        http.post(format!("http://{}/v1/conversations/{cid}/site-read", fixture.service.address)).bearer_auth(API_TOKEN)
            .json(&json!({"messageId":message(&shown, "show"),"path":path,"offset":offset,"length":length}))
    };
    let response = request(&c.id, None, 0, 0).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let metadata = response.bytes().await.unwrap();
    assert_eq!(metadata.last(), Some(&b'\n'));
    let entry: Value = serde_json::from_slice(&metadata).unwrap();
    assert_eq!(entry["size"], 5);
    assert_eq!(entry["path"], "/index.html");
    let asset = "/slides/1%20%2B%202.webp";
    let packet = request(&c.id, Some(asset), 1, 256 * 1024)
        .send()
        .await
        .unwrap()
        .bytes()
        .await
        .unwrap();
    let mut parts = packet.splitn(2, |b| *b == b'\n');
    assert_eq!(
        serde_json::from_slice::<Value>(parts.next().unwrap()).unwrap(),
        json!({"size":5,"mime":"image/webp","path":asset})
    );
    assert_eq!(parts.next().unwrap(), [0xff, 10, 0, 42]);
    assert_eq!(
        request(&other.id, None, 0, 1)
            .send()
            .await
            .unwrap()
            .status(),
        404
    );
    assert_eq!(
        request(&c.id, None, 0, 256 * 1024 + 1)
            .send()
            .await
            .unwrap()
            .status(),
        400
    );
    assert_eq!(
        request(&c.id, None, u64::MAX, 1)
            .send()
            .await
            .unwrap()
            .status(),
        416
    );
    for path in [
        "/../private",
        "/%2e%2e/private",
        "//private",
        "/link",
        "/out/private",
        "/abs%2Fprivate",
        "/missing",
    ] {
        assert!(
            request(&c.id, Some(path), 0, 10)
                .send()
                .await
                .unwrap()
                .status()
                .is_client_error(),
            "{path}"
        );
    }
    fixture.service.close().await.unwrap();
}

#[tokio::test]
async fn session_site_needs_only_edit_approval_and_reopens_from_the_fork_after_restart() {
    let profile = directory();
    let provider = FakeProvider::new(vec![
        response(vec![
            ProviderEvent::ToolCall(ToolCall {
                id: "write".into(),
                name: "edit_file".into(),
                arguments: json!({"path":"$SESSION/deck/index.html","new_text":"<p>fork</p>"})
                    .as_object()
                    .unwrap()
                    .clone(),
            }),
            show("show", json!({"path":"$SESSION/deck/index.html"})),
            show(
                "inspect",
                json!({"mode":"inspect","path":"$SESSION/deck/index.html","width":640,"preferred_height":null}),
            ),
            show(
                "bad-mode",
                json!({"mode":"private","path":"$SESSION/deck/index.html"}),
            ),
            show(
                "mixed",
                json!({"mode":"show","path":"$SESSION/deck/index.html","width":640}),
            ),
            ProviderEvent::Done,
        ]),
        answer(),
        response(vec![
            show("disabled", json!({"path":"$SESSION/deck/index.html"})),
            show(
                "disabled-inspect",
                json!({"mode":"inspect","path":"$SESSION/deck/index.html"}),
            ),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let (service, client) = file_service(profile.path(), provider.clone(), false).await;
    let settings = SessionSettings {
        auto_approve: false,
        ..Default::default()
    };
    let c: ConversationSnapshot = serde_json::from_value(
        client
            .call(
                "POST",
                "/v1/conversations",
                Some(json!({"model":"fake", "workspace":null, "settings":settings})),
            )
            .await
            .unwrap(),
    )
    .unwrap();
    client.submit(&c.id, "write and show").await.unwrap();
    let a = until_api(&client, &c.id, |s| s.approval.is_some())
        .await
        .approval
        .unwrap();
    assert_eq!(a.call.name, "edit_file");
    client
        .approve(&c.id, &a.operation_id, &a.id, true)
        .await
        .unwrap();
    let shown = terminal(&client, &c.id).await;
    assert_eq!(
        tool_result(&shown, "show", ToolOutcome::Completed).1,
        json!({"type":"site", "path":"$SESSION/deck/index.html", "root":"$SESSION/deck", "preferredHeight":null})
    );
    // A bare Cargo build can publish but can't privately render. Never fall back to publication.
    let (error, details) = tool_result(&shown, "inspect", ToolOutcome::Failed);
    assert!(error.contains("packaged macOS helper") && details.is_null());
    for id in ["bad-mode", "mixed"] {
        assert!(tool_result(&shown, id, ToolOutcome::Failed).1.is_null());
    }
    {
        let requests = provider.requests.lock().unwrap();
        let tools = &requests[0].tools;
        assert!(!tools.iter().any(|tool| tool.name == "inspect_file"));
        let preview = tools.iter().find(|tool| tool.name == "show_file").unwrap();
        let properties = &preview.parameters["properties"];
        assert_eq!(properties["mode"]["enum"], json!(["show"]));
        assert!(properties.get("width").is_none() && properties.get("height").is_none());
    }
    let fork = client.fork(&c.id).await.unwrap();
    client.delete(&c.id).await.unwrap();
    service.close().await.unwrap();
    let (service, client) = file_service(profile.path(), provider, false).await;
    let url = open(&client, &fork, "show").await;
    assert_eq!(
        Client::builder()
            .no_proxy()
            .build()
            .unwrap()
            .get(url)
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap(),
        "<p>fork</p>"
    );
    client
        .call(
            "PATCH",
            &format!("/v1/conversations/{}", fork.id),
            Some(json!({"disabledTools":["inspect_file"]})),
        )
        .await
        .unwrap();
    client.submit(&fork.id, "show").await.unwrap();
    let disabled = terminal(&client, &fork.id).await;
    assert_eq!(disabled.metadata.disabled_tools, ["show_file"]);
    for id in ["disabled", "disabled-inspect"] {
        tool_result(&disabled, id, ToolOutcome::NotExecuted);
    }
    service.close().await.unwrap();
}
