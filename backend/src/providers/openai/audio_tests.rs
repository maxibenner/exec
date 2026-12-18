//! Catalog and wire tests only: no credentials, transport or model calls.
use super::*;
use crate::providers::{ProviderRegistry, summary_compaction};

struct Catalog(Mutex<Value>);
#[async_trait]
impl ChatProvider for Catalog {
    async fn models(&self, _: CancellationToken) -> Result<Vec<ChatModel>> {
        catalog::parse(&self.0.lock().unwrap())
    }
    fn audio_account(&self, _: &str) -> Option<String> {
        Some("synthetic".into())
    }
    async fn audio_grant(&self, model: &str, cancel: CancellationToken) -> Result<Option<String>> {
        Ok(catalog::accepts_audio(&self.models(cancel).await?, model).then(|| "synthetic".into()))
    }
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("a capability check must not invoke inference")
    }
}

#[tokio::test]
async fn qualified_catalog_uses_only_current_accounts_input_modalities() {
    let listing = |modalities: Value| {
        json!({"models":[
            {"slug":"shared", "input_modalities":modalities},
            {"slug":"audio-in-name", "output_modalities":["audio"]},
            {"slug":"hidden", "visibility":"hide", "input_modalities":["audio"]}
        ]})
    };
    let primary = Arc::new(Catalog(Mutex::new(listing(json!(["text", "image"])))));
    let other = Arc::new(Catalog(Mutex::new(listing(json!(["text", "audio"])))));
    let registry = ProviderRegistry::new(
        "openai",
        vec![
            ("openai".into(), primary),
            ("openai-work".into(), other.clone()),
        ],
    )
    .unwrap();
    let models = registry.models(CancellationToken::new()).await.unwrap();
    let model = |id| models.iter().find(|m| m.id == id).unwrap();
    assert_eq!(model("openai/shared").accepts_images, Some(true));
    assert_eq!(model("openai/shared").accepts_audio, Some(false));
    assert_eq!(
        model("openai-work/shared").provider.as_deref(),
        Some("openai-work")
    );
    assert_eq!(json!(model("openai-work/shared"))["acceptsAudio"], true);
    for (id, expected) in [
        ("openai-work/shared", true),
        ("openai/shared", false),
        ("openai-work/audio-in-name", false),
        ("openai-work/hidden", false),
    ] {
        assert_eq!(
            registry
                .accepts_audio(id, CancellationToken::new())
                .await
                .unwrap(),
            expected
        );
    }
    // The registry still has a positive display observation, but the selected account no longer does.
    *other.0.lock().unwrap() = listing(json!(["text", "image"]));
    assert!(
        !registry
            .accepts_audio("openai-work/shared", CancellationToken::new())
            .await
            .unwrap()
    );
    let legacy: ChatModel = serde_json::from_value(json!({"id":"legacy","name":"Legacy"})).unwrap();
    assert_eq!(legacy.accepts_audio, None);
    assert!(json!(legacy).get("acceptsAudio").is_none());
}

fn request(messages: Vec<ContextMessage>) -> ProviderRequest {
    ProviderRequest {
        message_ids: messages.iter().map(|_| new_id()).collect(),
        messages,
        incomplete_message_ids: Default::default(),
        images: Default::default(),
        audio: Default::default(),
        audio_admissions: Default::default(),
        model: "selected-slug".into(),
        instructions: String::new(),
        effort: None,
        provider_state: None,
        tools: vec![],
        cancel: CancellationToken::new(),
    }
}
fn clip(mime: &str, data: &str) -> AudioInput {
    AudioInput {
        media_type: mime.into(),
        base64: data.into(),
    }
}

#[test]
fn mixed_user_payload_contains_only_explicit_native_inputs_and_fits_one_body_limit() {
    // Even an audio filename in the ordinary file manifest is only text; no file is opened.
    let manifest = file_context(
        "An ordinary attachment",
        &[FileRef {
            media: None,
            id: new_id(),
            name: "ordinary.mp3".into(),
            path: "/synthetic/ordinary.mp3".into(),
            byte_count: 7,
            sha256: "1".repeat(64),
        }],
        &[],
    );
    let mut r = request(vec![
        ContextMessage::User {
            text: manifest.clone(),
        },
        ContextMessage::User {
            text: "Listen and look".into(),
        },
    ]);
    r.audio.insert(
        1,
        vec![
            clip("audio/wav", "AQI="),
            clip("audio/mpeg", "Aw=="),
            clip("audio/mp4", "BA=="),
        ],
    );
    assert_eq!(OpenAIProvider::response_limit(&r), MAX_INLINE_REQUEST_BYTES); // audio alone
    r.images.insert(
        1,
        vec![ImageInput {
            media_type: "image/png".into(),
            base64: "BQ==".into(),
        }],
    );
    let value = body(&r, &Context::default()).unwrap();
    assert_eq!(value["model"], "selected-slug");
    assert_eq!(
        value["input"],
        json!([
            {"role":"user","content":manifest},
            {"role":"user","content":[
                {"type":"input_text","text":"Listen and look"},
                {"type":"input_image","image_url":"data:image/png;base64,BQ=="},
                {"type":"input_audio","audio_url":"data:audio/wav;base64,AQI="},
                {"type":"input_audio","audio_url":"data:audio/mpeg;base64,Aw=="},
                {"type":"input_audio","audio_url":"data:audio/mp4;base64,BA=="}
            ]}
        ])
    );
    // A provider echo must not become an alternative source of input_audio on replay.
    assert!(validate_output(&[value["input"][1].clone()]).is_err());
    let len = value.to_string().len();
    assert_eq!(encode_response_request(&value, len).unwrap().len(), len);
    assert!(matches!(
        encode_response_request(&value, len - 1),
        Err(Error::Provider(Failure::Request))
    ));
}

#[test]
fn projections_drop_covered_audio_and_keep_the_retained_user_binding() {
    let user = |text: &str| ContextMessage::User { text: text.into() };
    let mut r = request(vec![
        user("covered"),
        ContextMessage::Assistant {
            text: "heard".into(),
            calls: vec![],
        },
        user("retained"),
    ]);
    r.audio.insert(0, vec![clip("audio/wav", "AQ==")]);
    r.audio.insert(2, vec![clip("audio/mpeg", "Ag==")]);
    let through = r.message_ids[1].clone();
    let compacted = json!({"type":"compaction", "encrypted_content":"opaque"});
    let native = Context {
        prefix: Some(Prefix {
            through: through.clone(),
            includes_incomplete: true,
            output: vec![compacted.clone()],
        }),
        ..Default::default()
    };
    assert_eq!(
        input(&r, &native).unwrap(),
        vec![
            compacted,
            json!({"role":"user","content":[
                {"type":"input_text","text":"retained"}, {"type":"input_audio","audio_url":"data:audio/mpeg;base64,Ag=="}
            ]})
        ]
    );
    let summary =
        serde_json::from_value(json!({"version":1,"boundary_id":through,"text":"summary"}))
            .unwrap();
    let projected = summary_compaction::project(r.clone(), Some(&summary))
        .unwrap()
        .request;
    assert_eq!(projected.audio.keys().copied().collect::<Vec<_>>(), [1]);
    assert_eq!(projected.message_ids[1], r.message_ids[2]);
    assert_eq!(projected.audio[&1][0].base64, "Ag==");
    r.audio.insert(1, vec![clip("audio/wav", "Aw==")]); // not a user message
    assert!(input(&r, &native).is_err());
    assert!(summary_compaction::project(r, Some(&summary)).is_err());
}

#[tokio::test]
async fn text_summary_refuses_an_audio_prefix_without_inference() {
    let mut r = request(vec![ContextMessage::User {
        text: "Listen".into(),
    }]);
    r.audio.insert(0, vec![clip("audio/wav", "AQ==")]);
    let no_inference = Catalog(Mutex::new(Value::Null));
    assert!(matches!(
        summary_compaction::compact(&no_inference, r, None, None).await,
        Err(Error::Invalid(
            "Text summary compaction does not support audio input."
        ))
    ));
}

#[test]
fn reject_media_on_unsuccessful_tools_and_echoed_input_parts() {
    let mut r = request(vec![ContextMessage::Tool {
        call_id: "inspect".into(),
        text: String::new(),
        outcome: ToolOutcome::Denied,
    }]);
    r.audio.insert(0, vec![clip("audio/wav", "AQ==")]);
    assert!(input(&r, &Context::default()).is_err());
    assert!(summary_compaction::project(r, None).is_err());
    for kind in ["input_audio", "input_image"] {
        assert!(validate_output(&[json!({"output":[{"content":[{"type":kind}]}]})]).is_err());
    }
}
