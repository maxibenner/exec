use super::*;
use crate::sse::ByteStream;
use bytes::Bytes;
use futures_util::StreamExt;
use tokio::time::{self, Duration};

const MIME: &str = "text/event-stream; charset=utf-8";

async fn fixture(url: &str) -> Fixture {
    let mut f = Fixture::new(
        json!([entry("feed", "stream", url), entry("text", "text", URL)]),
        false,
        false,
    )
    .await;
    f.endpoint = "illustration-stream";
    f
}
fn sse(body: ByteStream) -> PageResponse {
    PageResponse {
        status: 200,
        content_type: MIME.into(),
        location: None,
        body,
    }
}
async fn records(r: Response<Body>) -> Vec<Value> {
    assert_eq!(r.status(), 200);
    assert_eq!(r.headers()["content-type"], "application/x-ndjson");
    assert_eq!(r.headers()["cache-control"], "no-store");
    let bytes = to_bytes(r.into_body(), 4 * 1024 * 1024).await.unwrap();
    let text = std::str::from_utf8(&bytes).unwrap();
    assert!(text.is_empty() || text.ends_with('\n'));
    text.lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect()
}

#[tokio::test]
async fn stream_contacts_only_its_declared_public_target_and_accepts_only_sse() {
    let private = fixture("https://private.example.com/a").await;
    assert_eq!(private.get("feed").await.status(), 502);
    assert!(private.public.requested.lock().unwrap().is_empty());
    let mut f = fixture(URL).await;
    assert_eq!(f.get("text").await.status(), 404);
    f.endpoint = "illustration-source";
    assert_eq!(f.get("feed").await.status(), 404);
    assert!(f.public.resolved.lock().unwrap().is_empty());
    f.endpoint = "illustration-stream";
    for (status, mime, target) in [
        (307, MIME, Some("/other")),
        (401, MIME, None),
        (206, MIME, None),
        (200, "text/plain", None),
    ] {
        f.queue(response(status, mime, target, vec![]));
        assert_eq!(f.get("feed").await.status(), 502);
    }
    let before = f.conversation.record();
    f.queue(sse(Box::pin(stream::iter([
        Ok(Bytes::from_static(
            b"\xef\xbb\xbf:heartbeat\r\nid: 9\nretry: 12\nevent: update\rdata: caf\xc3",
        )),
        Ok(Bytes::from_static(b"\xa9\r")),
        Ok(Bytes::from_static(
            b"\ndata: \"x\"\r\n\r\ndata:\n\ndata: never dispatch at EOF\n",
        )),
    ]))));
    assert_eq!(
        records(f.get("feed").await).await,
        [
            json!({"value":"café\n\"x\""}),
            json!({"value":""}),
            json!({"control":"end"})
        ]
    );
    assert_eq!(*f.public.requested.lock().unwrap(), [URL; 5]);
    assert_eq!(*f.public.resolved.lock().unwrap(), ["example.com"; 5]);
    assert_eq!(f.conversation.record(), before);
}

/// The drop witness lives in the stream even if a backpressured worker never polls it again.
fn stall(after: &'static [u8]) -> (PageResponse, tokio::sync::oneshot::Receiver<()>) {
    let (held, witness) = tokio::sync::oneshot::channel();
    let body = async_stream::stream! {
        let _held = held;
        if !after.is_empty() { yield Ok(Bytes::from_static(after)); }
        std::future::pending::<()>().await;
    };
    (sse(Box::pin(body)), witness)
}

#[tokio::test]
async fn first_event_arrives_on_tcp_before_eof_and_disconnecting_drops_upstream() {
    let f = fixture(URL).await;
    let (upstream, dropped) = stall(b"data: first\n\n");
    f.queue(upstream);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let host = f.host.clone();
    let server = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let permit = Arc::new(Semaphore::new(1)).try_acquire_owned().unwrap();
        serve_connection(host, socket, permit).await;
    });
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(3))
        .build()
        .unwrap();
    let mut response = client
        .post(format!(
            "http://{addr}/v1/conversations/{}/illustration-stream",
            f.conversation.id
        ))
        .bearer_auth(TOKEN)
        .json(&f.input("feed"))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(
        response.chunk().await.unwrap().unwrap(),
        "{\"value\":\"first\"}\n"
    );
    drop(response);
    drop(client);
    assert!(
        time::timeout(Duration::from_secs(3), dropped)
            .await
            .unwrap()
            .is_err()
    );
    time::timeout(Duration::from_secs(3), server)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(*f.public.requested.lock().unwrap(), [URL]);
}

#[tokio::test(start_paused = true)]
async fn unpolled_or_backpressured_stream_drops_on_cancel_revoke_dispose_and_timeout() {
    for (end, prefix) in [
        ("cancel", &b""[..]),
        ("fetch_content", &b""[..]),
        ("show_file", &b"data:q\n\ndata:r\n\n"[..]),
        ("dispose", &b""[..]),
        ("clear", &b"data:private\n\n"[..]),
        ("idle", &b":alive\n\n"[..]),
        ("deadline", &b"data:q\n\ndata:r\n\n"[..]),
    ] {
        let f = fixture(URL).await;
        let (upstream, dropped) = stall(prefix);
        f.queue(upstream);
        let cancel = CancellationToken::new();
        let r = dispatch(f.host.clone(), f.request(f.input("feed")), cancel.clone()).await;
        tokio::task::yield_now().await;
        match end {
            "cancel" => cancel.cancel(),
            "dispose" => f.conversation.dispose().unwrap(),
            "clear" => {
                f.host
                    .options
                    .manager
                    .clear(&f.conversation.id)
                    .await
                    .unwrap();
            }
            "idle" | "deadline" => {}
            tool => {
                f.conversation
                    .update_disabled_tools(vec![tool.into()])
                    .await
                    .unwrap();
            }
        }
        let wait = match end {
            "idle" => 46,
            "deadline" => 301,
            _ => 2,
        };
        assert!(
            time::timeout(Duration::from_secs(wait), dropped)
                .await
                .expect(end)
                .is_err()
        );
        assert!(records(r).await.is_empty(), "{end}");
        assert_eq!(*f.public.requested.lock().unwrap(), [URL]);
    }
}

#[tokio::test(start_paused = true)]
async fn healthy_lease_releases_its_slot_before_renew_and_rechecks_at_delivery() {
    for finish in ["renew", "revoke", "cancel", "stop"] {
        let f = fixture(URL).await;
        let events = stream::repeat(()).then(|_| async {
            time::sleep(Duration::from_secs(30)).await;
            Ok(Bytes::from_static(b"data: {\"control\":\"renew\"}\n\n"))
        });
        f.queue(sse(Box::pin(events)));
        let start = time::Instant::now();
        let cancel = CancellationToken::new();
        let r = dispatch(f.host.clone(), f.request(f.input("feed")), cancel.clone()).await;
        let mut body = r.into_body().into_data_stream();
        for _ in 0..9 {
            // Upstream text can never impersonate a local control record.
            let line = body.next().await.unwrap().unwrap();
            assert_eq!(
                serde_json::from_slice::<Value>(&line).unwrap(),
                json!({"value":r#"{"control":"renew"}"#})
            );
        }
        let _slots = time::timeout(
            Duration::from_secs(31),
            f.host.markdown_images.stream_slots.acquire_many(2),
        )
        .await
        .unwrap()
        .unwrap();
        assert!((295..=300).contains(&start.elapsed().as_secs()));
        match finish {
            "revoke" => f.conversation.dispose().unwrap(),
            "cancel" => cancel.cancel(),
            "stop" => f.host.stop.cancel(),
            _ => assert_eq!(
                body.next().await.unwrap().unwrap(),
                "{\"control\":\"renew\"}\n"
            ),
        }
        assert!(body.next().await.is_none(), "{finish}");
        assert_eq!(*f.public.requested.lock().unwrap(), [URL]);
    }
}

#[tokio::test]
async fn dedicated_capacity_does_not_consume_finite_slots() {
    let mut f = fixture(URL).await;
    let mut held = vec![];
    for _ in 0..2 {
        f.queue(sse(Box::pin(stream::pending())));
        let r = f.get("feed").await;
        assert_eq!(r.status(), 200);
        held.push(r);
    }
    assert_eq!(f.get("feed").await.status(), 503);
    f.endpoint = "illustration-source";
    let _image_slot = f.host.markdown_images.admit().unwrap();
    f.queue(response(200, "text/plain", None, b"ok".to_vec()));
    assert_eq!(value(f.get("text").await).await, json!({"value":"ok"}));
    drop(held);
    let _released = time::timeout(
        Duration::from_secs(1),
        f.host.markdown_images.stream_slots.acquire_many(2),
    )
    .await
    .unwrap()
    .unwrap();
}

#[tokio::test]
async fn framing_errors_and_resource_limits_terminate_without_forwarding_or_retrying() {
    let f = fixture(URL).await;
    // Each prefix would otherwise be ignorable SSE (a comment or blank lines).
    // The following valid record must never pass the violated boundary.
    let long_line = Bytes::from(format!(":{}\n\n", "x".repeat(8192)));
    let long_event = Bytes::from(format!(
        "{}\n",
        format!(":{}\n", "x".repeat(4096)).repeat(4)
    ));
    let full_chunk = Bytes::from(format!(":{}\n\n", "x".repeat(4093)).repeat(16));
    let valid = Bytes::from_static(b"data:ok\n\n");
    for (reason, prefix) in [
        ("line", vec![Ok(long_line)]),
        ("event", vec![Ok(long_event)]),
        ("chunk", vec![Ok(Bytes::from(vec![b'\n'; 65537]))]),
        ("aggregate", vec![Ok(full_chunk); 32]),
        ("chunks", vec![Ok(Bytes::new()); 16384]),
        ("UTF-8", vec![Ok(Bytes::from_static(b"data:\xff\n\n"))]),
        ("transport", vec![Err(Error::Internal)]),
    ] {
        f.queue(sse(Box::pin(stream::iter(
            prefix.into_iter().chain([Ok(valid.clone())]),
        ))));
        assert!(records(f.get("feed").await).await.is_empty(), "{reason}");
    }
    assert_eq!(f.public.requested.lock().unwrap().len(), 7);
}

#[tokio::test(start_paused = true)]
async fn rate_and_event_count_are_terminal_not_reconnect_or_delayed_replay() {
    let f = fixture(URL).await;
    for (interval_ms, expected) in [(0, 8), (150, 1024)] {
        let events = stream::iter(0..expected + 1).then(move |_| async move {
            time::sleep(Duration::from_millis(interval_ms)).await;
            Ok(Bytes::from_static(b"data: sample\n\n"))
        });
        f.queue(sse(Box::pin(events)));
        assert_eq!(
            records(f.get("feed").await).await,
            vec![json!({"value":"sample"}); expected]
        );
    }
    assert_eq!(f.public.requested.lock().unwrap().len(), 2);
}
