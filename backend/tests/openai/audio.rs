//! Real subscription adapter and session lookup; only the transport and credentials are synthetic.
use super::*;
use futures_util::{StreamExt, TryStreamExt};

const SLUG: &str = "gpt-6.2-sol";

async fn audio_request(provider: &OpenAIProvider) -> ProviderRequest {
    let id = new_id();
    let account = provider
        .audio_grant(SLUG, CancellationToken::new())
        .await
        .unwrap()
        .unwrap();
    ProviderRequest {
        model: SLUG.into(),
        messages: vec![ContextMessage::User {
            text: "Listen".into(),
        }],
        message_ids: vec![id.clone()],
        audio_admissions: [(
            id,
            AudioAdmission {
                account,
                required: true,
            },
        )]
        .into(),
        audio: [(
            0,
            vec![AudioInput {
                media_type: "audio/wav".into(),
                base64: "AQ==".into(),
            }],
        )]
        .into(),
        images: Default::default(),
        incomplete_message_ids: Default::default(),
        provider_state: None,
        instructions: String::new(),
        effort: None,
        tools: vec![],
        cancel: CancellationToken::new(),
    }
}

#[tokio::test]
async fn preflight_reuses_catalog_but_audio_dispatch_requires_fresh_unique_slug() {
    let root = support::directory();
    let capable = json!({"slug":SLUG,"input_modalities":["text","audio"]});
    let models = Arc::new(Mutex::new(json!([capable])));
    let listing = models.clone();
    let transport = Fake::new(move |r| {
        let reply = match r.endpoint {
            Endpoint::Models => {
                assert!(r.body.is_none());
                response(json!({"models": *listing.lock().unwrap()}))
            }
            Endpoint::Responses => {
                let body: Value = serde_json::from_str(r.body.as_ref().unwrap()).unwrap();
                assert_eq!(body["model"], SLUG);
                assert_eq!(
                    body["input"][0]["content"][1]["audio_url"],
                    "data:audio/wav;base64,AQ=="
                );
                wire(vec![
                    json!({"type":"response.completed","response":{"status":"completed","output":[
                        phased_message("a", json!("final_answer"), "Done")
                    ]}}),
                ])
            }
            _ => panic!("unexpected endpoint"),
        };
        async move { Ok(reply) }
    });
    let auth = Authentication::open(
        root.path().join("unused.json"),
        Some(json!(session(false)).to_string()),
        transport.clone(),
    )
    .await
    .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    let count = || transport.requests.lock().unwrap().len();
    let request = audio_request(&provider).await;
    for (model, expected) in [(SLUG, true), (SLUG, true), ("absent", false)] {
        assert_eq!(
            provider
                .accepts_audio(model, request.cancel.clone())
                .await
                .unwrap(),
            expected
        );
    }
    assert_eq!(count(), 1); // Cold hydration only, including for the negative lookup.
    let events: Vec<_> = provider
        .stream(request.clone())
        .try_collect()
        .await
        .unwrap();
    assert!(matches!(events.last(), Some(ProviderEvent::Done)));
    assert_eq!(count(), 3); // One fresh catalog followed by Responses.

    for denied in [
        json!([capable, capable]),
        json!([]),
        json!([{"slug":SLUG,"input_modalities":["text"]}]),
    ] {
        *models.lock().unwrap() = denied;
        let before = count();
        assert!(matches!(
            provider.stream(request.clone()).next().await,
            Some(Err(Error::Invalid(_)))
        ));
        assert!(
            !provider
                .accepts_audio(SLUG, request.cancel.clone())
                .await
                .unwrap()
        );
        assert_eq!(count(), before + 1); // Only Models, never Responses or a preflight retry.
    }
}

#[tokio::test]
async fn dispatch_capability_loss_omits_only_historical_audio_for_chat_and_compaction() {
    let root = support::directory();
    let catalogs = AtomicUsize::new(0);
    let transport = Fake::new(move |r| {
        let reply = match r.endpoint {
            Endpoint::Models => {
                let mut inputs = vec!["text", "image"];
                if catalogs.fetch_add(1, Ordering::SeqCst) == 0 {
                    inputs.push("audio");
                }
                response(json!({"models":[{"slug":SLUG,"input_modalities":inputs}]}))
            }
            Endpoint::Responses => {
                let body: Value = serde_json::from_str(r.body.as_ref().unwrap()).unwrap();
                assert!(!body.to_string().contains("input_audio"));
                assert!(!body.to_string().contains("data:audio"));
                let parts = &body["input"][0]["content"];
                let text = parts[0]["text"].as_str().unwrap();
                assert!(
                    text.starts_with("Listen\n") && text.contains("Do not claim to have heard")
                );
                assert_eq!(parts[1]["type"], "input_image");
                assert_eq!(body["input"][1]["content"], "Next");
                let output = if body["input"][2]["type"] == "compaction_trigger" {
                    json!({"type":"compaction", "encrypted_content":"summary"})
                } else {
                    phased_message("a", json!("final_answer"), "Done")
                };
                wire(vec![
                    json!({"type":"response.completed","response":{"status":"completed","output":[output]}}),
                ])
            }
            _ => panic!("unexpected endpoint"),
        };
        async move { Ok(reply) }
    });
    let auth = Authentication::open(
        root.path().join("unused.json"),
        Some(json!(session(false)).to_string()),
        transport.clone(),
    )
    .await
    .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    let mut request = audio_request(&provider).await;
    request
        .audio_admissions
        .values_mut()
        .next()
        .unwrap()
        .required = false;
    request
        .images
        .insert(0, vec![image_input(image::ImageFormat::Png)]);
    request.message_ids.push(new_id());
    request.messages.push(ContextMessage::User {
        text: "Next".into(),
    });
    provider
        .stream(request.clone())
        .try_collect::<Vec<_>>()
        .await
        .unwrap();
    provider.compact(request.clone()).await.unwrap();

    // A mixed request must fail as a whole; an older optional group cannot mask new input.
    let mut required = request.audio_admissions.values().next().unwrap().clone();
    required.required = true;
    request
        .audio_admissions
        .insert(request.message_ids[1].clone(), required);
    request.audio.insert(1, request.audio[&0].clone());
    assert!(matches!(
        provider.stream(request).next().await,
        Some(Err(Error::Invalid(_)))
    ));
    assert_eq!(
        transport
            .requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| matches!(r.endpoint, Endpoint::Responses))
            .count(),
        2
    );
}

#[tokio::test]
async fn audio_upload_cannot_cross_a_reloaded_identity_or_reuse_its_preflight() {
    let root = support::directory();
    let path = root.path().join("credentials.json");
    save(&path, &session(false));
    let transport = Fake::new(|r| async move {
        assert!(matches!(r.endpoint, Endpoint::Models));
        Ok(response(
            json!({"models":[{"slug":SLUG,"input_modalities":["text","audio"]}]}),
        ))
    });
    let auth = Authentication::open(path.clone(), None, transport.clone())
        .await
        .unwrap();
    let provider = OpenAIProvider::new(auth, transport.clone());
    let request = audio_request(&provider).await;
    assert!(
        provider
            .accepts_audio(SLUG, request.cancel.clone())
            .await
            .unwrap()
    );
    let mut replacement = session(false);
    replacement.account_id = "other-account".into();
    replacement.access_token = access(&replacement.account_id);
    save(&path, &replacement);
    assert!(matches!(
        provider.compact(request.clone()).await,
        Err(Error::Cancelled)
    ));
    assert_eq!(transport.requests.lock().unwrap().len(), 1); // No request redirected to the replacement.
    // A different conversation can now obtain its own positive grant for the same slug.
    let replacement = audio_request(&provider).await;
    assert_ne!(
        replacement
            .audio_admissions
            .values()
            .next()
            .unwrap()
            .account,
        request.audio_admissions.values().next().unwrap().account
    );
    for required in [true, false] {
        let mut replay = request.clone();
        replay
            .audio_admissions
            .values_mut()
            .next()
            .unwrap()
            .required = required;
        assert!(matches!(
            provider.stream(replay).next().await,
            Some(Err(Error::Invalid(_)))
        ));
    }
    let requests = transport.requests.lock().unwrap();
    assert_eq!(requests.len(), 2);
    assert_eq!(requests[1].account.as_deref(), Some("other-account"));
}
