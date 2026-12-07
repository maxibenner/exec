use super::send;
use axum::body::{Body, to_bytes};
use hyper::{Request, Response, body::Incoming, server::conn::http1, service::service_fn};
use hyper_util::rt::TokioIo;
use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use std::{
    io,
    net::SocketAddr,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering::SeqCst},
    },
    time::Duration,
};
use tokio::{net::TcpListener, time::Instant};
use tokio_util::sync::CancellationToken;

const BODY: &str = "test prompt";

struct Dns {
    failures: usize,
    calls: AtomicUsize,
}

impl Resolve for Dns {
    fn resolve(&self, _: Name) -> Resolving {
        let fail = self.calls.fetch_add(1, SeqCst) < self.failures;
        Box::pin(async move {
            if fail {
                return Err(io::Error::other("test DNS failure").into());
            }
            // reqwest supplies the port from the URL.
            let addr = SocketAddr::from(([127, 0, 0, 1], 0));
            Ok(Box::new(std::iter::once(addr)) as Addrs)
        })
    }
}

fn post(port: u16, failures: usize) -> (reqwest::RequestBuilder, Arc<Dns>) {
    let dns = Arc::new(Dns {
        failures,
        calls: AtomicUsize::new(0),
    });
    let client = reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .retry(reqwest::retry::never())
        .dns_resolver(dns.clone())
        .build()
        .unwrap();
    let request = client
        .post(format!("http://chat.invalid:{port}/chat"))
        .body(BODY);
    (request, dns)
}

async fn chat_server(lose_first_response: bool) -> (u16, Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let posts = Arc::new(AtomicUsize::new(0));
    let received = posts.clone();
    tokio::spawn(async move {
        loop {
            let (socket, _) = listener.accept().await.unwrap();
            let service = service_fn(|request: Request<Incoming>| async {
                assert_eq!(request.method(), hyper::Method::POST);
                let body = to_bytes(Body::new(request.into_body()), 1024)
                    .await
                    .unwrap();
                assert_eq!(body.as_ref(), BODY.as_bytes());
                if received.fetch_add(1, SeqCst) == 0 && lose_first_response {
                    // A service error closes the connection without sending headers.
                    return Err(io::Error::other("lost response"));
                }
                Ok(Response::new(Body::empty()))
            });
            let _ = http1::Builder::new()
                .keep_alive(false)
                .serve_connection(TokioIo::new(socket), service)
                .await;
        }
    });
    (port, posts)
}

#[tokio::test]
async fn two_connect_failures_then_one_successful_post() {
    let (port, posts) = chat_server(false).await;
    let (request, dns) = post(port, 2);
    let response = send(request, true, &CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(response.status(), reqwest::StatusCode::OK);
    assert_eq!(dns.calls.load(SeqCst), 3);
    assert_eq!(posts.load(SeqCst), 1);
}

#[tokio::test(start_paused = true)]
async fn persistent_connect_failure_respects_attempt_limit_and_opt_out() {
    for (retry_connect, attempts) in [(true, 3), (false, 1)] {
        let (request, dns) = post(80, usize::MAX);
        let error = tokio::time::timeout(
            Duration::from_secs(10),
            send(request, retry_connect, &CancellationToken::new()),
        )
        .await
        .expect("connect retries must terminate")
        .unwrap_err();
        assert_eq!(dns.calls.load(SeqCst), attempts);
        assert!(matches!(
            error,
            crate::Error::ProviderDetailed {
                reason: crate::ProviderFailure::Transport,
                detail: crate::ProviderDiagnostic::Transport {
                    phase: crate::ProviderTransportPhase::Send,
                    cause: crate::ProviderTransportKind::Connect,
                    ..
                },
            }
        ));
    }
}

#[tokio::test]
async fn lost_response_does_not_replay_an_accepted_post() {
    let (port, posts) = chat_server(true).await;
    let (request, dns) = post(port, 0);
    let error = send(request, true, &CancellationToken::new())
        .await
        .unwrap_err();
    let wire = serde_json::to_value(crate::core::DiagnosticFailure::from(&error)).unwrap();
    assert_eq!(wire["detail"]["phase"], "send");
    assert_eq!(wire["detail"]["cause"], "request");
    assert_eq!(wire["detail"]["network"]["protocol"], "incomplete_message");
    assert!(wire["detail"].get("status").is_none());
    assert_eq!(posts.load(SeqCst), 1);
    assert_eq!(dns.calls.load(SeqCst), 1);
}

#[tokio::test(start_paused = true)]
async fn cancellation_interrupts_backoff_before_the_next_attempt() {
    let (request, dns) = post(80, usize::MAX);
    let cancel = CancellationToken::new();
    let pending = send(request, true, &cancel);
    tokio::pin!(pending);
    // DNS fails immediately; let the first attempt settle without waiting out the backoff.
    tokio::select! {
        result = &mut pending => panic!("expected a pending retry, got {result:?}"),
        _ = tokio::time::sleep(Duration::from_millis(1)) => {}
    }
    assert_eq!(dns.calls.load(SeqCst), 1);
    let now = Instant::now();
    cancel.cancel();
    assert_eq!(pending.await.unwrap_err(), crate::Error::Cancelled);
    assert_eq!(Instant::now(), now, "cancellation waited for the backoff");
    assert_eq!(dns.calls.load(SeqCst), 1);
}
