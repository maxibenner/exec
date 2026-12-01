use support::{FakeProvider, client::AgentClient, complete, held_answer};
mod support;
use exec_agent::{
    Error, Result, core::*, manager::AgentManager, providers::ProviderRegistry, service::*,
};
use futures_util::stream::BoxStream;
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tokio_util::sync::CancellationToken;

#[derive(Default)]
struct Provider {
    finish_login: tokio::sync::Notify,
    connected: AtomicBool,
}
#[async_trait::async_trait]
impl ChatProvider for Provider {
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("sign-in/history must never invoke inference")
    }
    fn connections(&self) -> Vec<ProviderConnection> {
        vec![ProviderConnection {
            id: "openai".into(),
            name: "Fake browser provider".into(),
            connected: self.connected.load(Ordering::SeqCst),
            email: None,
            source: "fake".into(),
            manageable: true,
            blocked: false,
        }]
    }
    async fn connect(
        &self,
        _: &str,
        method: ConnectionMethod,
        challenge: tokio::sync::oneshot::Sender<AuthenticationChallenge>,
        cancel: CancellationToken,
    ) -> Result<()> {
        challenge
            .send(AuthenticationChallenge {
                authorization_url: "https://example.com/synthetic-auth-challenge".into(),
                device_code: (method == ConnectionMethod::DeviceCode).then(|| {
                    DeviceCodeChallenge {
                        user_code: "TEST-CODE".into(),
                        expires_at: 4_000_000_000,
                    }
                }),
            })
            .map_err(|_| Error::Cancelled)?;
        tokio::select! {
            _ = cancel.cancelled() => Err(Error::Cancelled),
            _ = self.finish_login.notified() => {
                self.connected.store(true, Ordering::SeqCst);
                Ok(())
            }
        }
    }
}

fn registry(chat: Arc<FakeProvider>, login: Arc<Provider>) -> Arc<ProviderRegistry> {
    Arc::new(
        ProviderRegistry::new(
            "chat",
            vec![("chat".into(), chat), ("openai".into(), login)],
        )
        .unwrap(),
    )
}

#[tokio::test]
async fn browser_sign_in_completes_while_another_provider_is_streaming() {
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let chat = FakeProvider::new(vec![held_answer(entered.clone(), release.clone())]);
    let login = Arc::new(Provider::default());
    let registry = registry(chat.clone(), login.clone());
    let manager = Arc::new(AgentManager::default());
    let session = manager
        .create(ConversationOptions::new(
            registry.clone(),
            "chat/test",
            "/tmp",
        ))
        .await
        .unwrap();
    let run = session.submit("keep streaming".into()).unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();

    let mut changes = manager.subscribe_changes();
    tokio::time::timeout(Duration::from_secs(5), async {
        let challenge = manager.connect(registry.clone(), "openai").await.unwrap();
        login.finish_login.notify_one();
        loop {
            let attempt = manager.connection_attempt().unwrap();
            if attempt.state != "running" {
                assert_eq!(attempt.id, challenge.attempt.id);
                assert_eq!(attempt.state, "completed");
                break;
            }
            changes.changed().await.unwrap();
        }
    })
    .await
    .expect("browser sign-in must not wait for the unrelated turn to end");
    assert!(
        registry
            .connections()
            .iter()
            .any(|c| c.id == "openai" && c.connected)
    );

    release.cancel();
    assert_eq!(complete(run).await.state, OperationState::Completed);
    assert_eq!(
        session.snapshot().messages.last().unwrap().text(),
        "Before after"
    );
    assert_eq!(chat.count(), 1);
    manager.close().await.unwrap();
}

#[tokio::test]
async fn browser_authentication_is_manager_owned_targeted_and_settles_before_shutdown() {
    let root = support::directory();
    let workspace = root.path().to_str().unwrap();
    let manager = Arc::new(AgentManager::default());
    let service = start_service(ServiceOptions {
        access: support::http_access(),
        manager: manager.clone(),
        provider: registry(FakeProvider::new(vec![]), Arc::new(Provider::default())),
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let c = client.create("chat/test", workspace).await.unwrap();
    let challenge = client.connect_browser("openai").await.unwrap();
    assert!(client.get(&c.id).await.is_ok());
    client.create("chat/test", workspace).await.unwrap();
    assert!(matches!(
        client.connect_browser("openai").await,
        Err(Error::Api(409))
    ));
    assert!(client.cancel_connection(&new_id()).await.is_err());
    client
        .cancel_connection(&challenge.attempt.id)
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        while client.connection_attempt().await.unwrap().unwrap().state == "running" {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert_eq!(
        client.connection_attempt().await.unwrap().unwrap().state,
        "interrupted"
    );
    let second = client.connect_browser("openai").await.unwrap();
    assert_ne!(second.attempt.id, challenge.attempt.id);
    service.close().await.unwrap();
    assert_eq!(manager.connection_attempt().unwrap().state, "interrupted");
}

#[tokio::test]
async fn device_login_is_explicit_and_keeps_the_existing_browser_wire_contract() {
    let manager = Arc::new(AgentManager::default());
    let service = start_service(ServiceOptions {
        access: support::http_access(),
        manager: manager.clone(),
        provider: Arc::new(Provider::default()),
        tools: vec![],
        address: "127.0.0.1:0".parse().unwrap(),
    })
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    for body in [
        serde_json::json!({"method":null}),
        serde_json::json!({"method":"unsupported"}),
        serde_json::json!({"method":"device_code","extra":true}),
    ] {
        assert!(matches!(
            client
                .call("POST", "/v1/providers/openai/connect", Some(body))
                .await,
            Err(Error::Api(400))
        ));
        assert!(manager.connection_attempt().is_none());
    }
    let challenge = client
        .call(
            "POST",
            "/v1/providers/openai/connect",
            Some(serde_json::json!({"method":"device_code"})),
        )
        .await
        .unwrap();
    assert_eq!(
        challenge["authorizationUrl"],
        "https://example.com/synthetic-auth-challenge"
    );
    assert!(challenge.get("authorizationURL").is_none());
    assert_eq!(challenge["deviceCode"]["userCode"], "TEST-CODE");
    assert_eq!(manager.connection_attempt().unwrap().state, "running");
    service.close().await.unwrap();
    assert_eq!(manager.connection_attempt().unwrap().state, "interrupted");
}

struct FailedStartup {
    cleanup: CancellationToken,
}
#[async_trait::async_trait]
impl ChatProvider for FailedStartup {
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("authentication never invokes inference")
    }
    async fn connect(
        &self,
        _: &str,
        _: ConnectionMethod,
        challenge: tokio::sync::oneshot::Sender<AuthenticationChallenge>,
        cancel: CancellationToken,
    ) -> Result<()> {
        // Mirror a registry wrapper: its inner provider drops the channel on failure,
        // then the wrapper awaits cache cleanup before returning that failure.
        drop(challenge);
        self.cleanup.cancelled().await;
        assert!(
            !cancel.is_cancelled(),
            "a failed startup was spuriously cancelled"
        );
        Err(Error::Provider(exec_agent::ProviderFailure::Authentication))
    }
}
#[tokio::test]
async fn prechallenge_failure_stays_failed_while_provider_cleanup_is_pending() {
    let manager = Arc::new(AgentManager::default());
    let cleanup = CancellationToken::new();
    assert!(
        manager
            .connect_with_method(
                Arc::new(FailedStartup {
                    cleanup: cleanup.clone()
                }),
                "openai",
                ConnectionMethod::DeviceCode,
            )
            .await
            .is_err()
    );
    assert_eq!(manager.connection_attempt().unwrap().state, "running");
    cleanup.cancel();
    tokio::time::timeout(Duration::from_secs(3), async {
        while manager.connection_attempt().unwrap().state == "running" {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let attempt = manager.connection_attempt().unwrap();
    assert_eq!(attempt.state, "failed");
    assert_eq!(
        attempt.error,
        Some(Error::Provider(exec_agent::ProviderFailure::Authentication).to_string())
    );
    manager.cancel_and_wait().await.unwrap();
}

#[tokio::test]
async fn caller_can_cancel_before_the_provider_presents_a_challenge() {
    let manager = Arc::new(AgentManager::default());
    let task_manager = manager.clone();
    let task = tokio::spawn(async move {
        task_manager
            .connect_with_method(
                Arc::new(NoChallenge),
                "openai",
                ConnectionMethod::DeviceCode,
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(3), async {
        while manager.connection_attempt().is_none() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    manager
        .cancel_connection(&manager.connection_attempt().unwrap().id)
        .unwrap();
    assert!(matches!(task.await.unwrap(), Err(Error::Cancelled)));
    manager.cancel_and_wait().await.unwrap();
    assert_eq!(manager.connection_attempt().unwrap().state, "interrupted");
}

struct NoChallenge;
#[async_trait::async_trait]
impl ChatProvider for NoChallenge {
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("authentication never invokes inference")
    }
    async fn connect(
        &self,
        _: &str,
        _: ConnectionMethod,
        challenge: tokio::sync::oneshot::Sender<AuthenticationChallenge>,
        cancel: CancellationToken,
    ) -> Result<()> {
        cancel.cancelled().await;
        drop(challenge);
        Err(Error::Cancelled)
    }
}
#[tokio::test(start_paused = true)]
async fn challenge_startup_timeout_cancels_and_settles_the_account_operation() {
    let manager = Arc::new(AgentManager::default());
    let task_manager = manager.clone();
    let task = tokio::spawn(async move {
        task_manager
            .connect_with_method(
                Arc::new(NoChallenge),
                "openai",
                ConnectionMethod::DeviceCode,
            )
            .await
    });
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(46)).await;
    assert!(task.await.unwrap().is_err());
    manager.cancel_and_wait().await.unwrap();
    assert_eq!(manager.connection_attempt().unwrap().state, "interrupted");
}
