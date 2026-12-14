//! Real HTTP/managed-file boundaries; only the model and its catalog are synthetic.
use super::*;
use async_trait::async_trait;
use exec_agent::{Error, Result};
use futures_util::stream::BoxStream;
use std::sync::{Arc, Mutex};

const WAV: &[u8] = include_bytes!("../fixtures/audio/silence.wav");
const MP3: &[u8] = include_bytes!("../fixtures/audio/silence.mp3");

struct Model {
    chat: Arc<FakeProvider>,
    checks: Mutex<Vec<String>>,
    hold_check: Option<CancellationToken>,
}
#[async_trait]
impl ChatProvider for Model {
    fn audio_account(&self, _: &str) -> Option<String> {
        Some("synthetic".into())
    }
    async fn audio_grant(&self, model: &str, cancel: CancellationToken) -> Result<Option<String>> {
        let first = {
            let mut checks = self.checks.lock().unwrap();
            let first = !checks.iter().any(|m| m == model);
            checks.push(model.into());
            first
        };
        if let Some(entered) = &self.hold_check {
            entered.cancel();
            cancel.cancelled().await;
            return Err(Error::Cancelled);
        }
        Ok(
            (model == "listen/model" || (model == "changed/model" && first))
                .then(|| "synthetic".into()),
        )
    }
    fn stream(&self, request: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        self.chat.stream(request)
    }
}
async fn start(root: &Path, model: Arc<Model>) -> (Service, AgentClient) {
    let service = start_persistent_service(
        root,
        model,
        false,
        "127.0.0.1:0".parse().unwrap(),
        support::http_access(),
    )
    .await
    .unwrap();
    let client = AgentClient::new(service.address).unwrap();
    let mut library = client.library().await.unwrap();
    library.automatic_titles = false;
    client.update_library(library).await.unwrap();
    (service, client)
}
fn assert_native(request: &ProviderRequest, message: &str, required: bool) {
    assert_eq!(request.audio_admissions[message].account, "synthetic");
    assert_eq!(request.audio_admissions[message].required, required);
    assert_eq!(request.audio.len(), 1);
    let (&index, inputs) = request.audio.first_key_value().unwrap();
    assert_eq!(request.message_ids[index], message);
    assert!(matches!(
        request.messages[index],
        ContextMessage::User { .. }
    ));
    assert_eq!(inputs.len(), 2);
    assert_eq!(inputs[0].base64, B64.encode(MP3));
    assert_eq!(inputs[1].base64, B64.encode(WAV));
}

fn pcm_wave(size: usize) -> Vec<u8> {
    // Mono signed 16-bit PCM at 48 kHz: the 30 MiB clip is under six minutes.
    let mut wav = WAV[..44].to_vec();
    wav[4..8].copy_from_slice(&((size - 8) as u32).to_le_bytes());
    wav[24..28].copy_from_slice(&48_000u32.to_le_bytes());
    wav[28..32].copy_from_slice(&96_000u32.to_le_bytes());
    wav[40..44].copy_from_slice(&((size - 44) as u32).to_le_bytes());
    wav.resize(size, 0xff); // Slash-heavy base64, as in unescaped client uploads.
    wav
}

#[tokio::test]
async fn http_upload_and_turn_share_the_full_attachment_budget() {
    const MIB: usize = 1024 * 1024;
    let root = tempfile::tempdir().unwrap();
    let chat = FakeProvider::new(vec![support::answer()]);
    let model = Arc::new(Model {
        chat: chat.clone(),
        checks: Default::default(),
        hold_check: None,
    });
    let (service, client) = start(&root.path().join("profile"), model).await;
    let id = client
        .create("listen/model", root.path().to_str().unwrap())
        .await
        .unwrap()
        .id;
    let route = format!("/v1/conversations/{id}/turns");
    let pcm = pcm_wave(30 * MIB);
    let large = upload(&client, &id, "large.WAV", &pcm).await;
    let rest = upload(&client, &id, "rest.wav", &pcm_wave(2 * MIB)).await;
    let extra = upload(&client, &id, "extra.mp3", MP3).await;
    let ordinary = upload(&client, &id, "data.bin", &pcm[..9 * MIB]).await;
    for (files, audio) in [
        (
            json!([large.id, rest.id, extra.id]),
            json!([large.id, rest.id, extra.id]),
        ),
        (json!([large.id, ordinary.id]), json!([])),
    ] {
        assert_eq!(
            client
                .call(
                    "POST",
                    &route,
                    Some(json!({"text":"", "files":files, "audio":audio}))
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    assert!(client.get(&id).await.unwrap().operation.is_none());
    assert_eq!(chat.count(), 0);

    let both = json!([large.id, rest.id]);
    client
        .call(
            "POST",
            &route,
            Some(json!({"text":"", "files":both, "audio":both})),
        )
        .await
        .unwrap();
    assert_eq!(
        terminal(&client, &id).await.operation.unwrap().state,
        OperationState::Completed
    );
    {
        let requests = chat.requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        let inputs = &requests[0].audio[&0];
        assert_eq!(inputs.len(), 2);
        assert_eq!(inputs[0].media_type, "audio/wav");
        assert!(B64.decode(&inputs[0].base64).unwrap() == pcm);
        assert!(B64.decode(&inputs[1].base64).unwrap() == pcm_wave(2 * MIB));
    }
    service.close().await.unwrap();
}

#[tokio::test]
async fn consent_binds_exact_files_and_survives_queue_fork_and_restart() {
    let root = tempfile::tempdir().unwrap();
    let profile = root.path().join("profile");
    let entered = CancellationToken::new();
    let release = CancellationToken::new();
    let chat = FakeProvider::new(vec![
        support::held_answer(entered.clone(), release.clone()),
        support::answer(),
        support::answer(),
        support::answer(),
        support::answer(),
    ]);
    let model = Arc::new(Model {
        chat: chat.clone(),
        checks: Default::default(),
        hold_check: None,
    });
    let (service, client) = start(&profile, model.clone()).await;
    let workspace = root.path().to_str().unwrap();
    let id = client.create("listen/model", workspace).await.unwrap().id;
    let other = client.create("listen/model", workspace).await.unwrap().id;
    let wav = upload(&client, &id, "one.WAV", WAV).await;
    let mp3 = upload(&client, &id, "two.mp3", MP3).await;
    let text = upload(&client, &id, "notes.txt", b"text").await;
    let extra = upload(&client, &id, "extra.mp3", MP3).await;
    let foreign = upload(&client, &other, "foreign.wav", WAV).await;
    let route = format!("/v1/conversations/{id}/turns");
    for (files, audio) in [
        (json!([wav.id]), json!([mp3.id])),
        (json!([wav.id, mp3.id]), json!([wav.id, wav.id])),
        (json!([text.id]), json!([text.id])),
        (json!([foreign.id]), json!([foreign.id])),
    ] {
        assert_eq!(
            client
                .call(
                    "POST",
                    &route,
                    Some(json!({"text":"", "files":files, "audio":audio}))
                )
                .await
                .unwrap_err(),
            Error::Api(400)
        );
    }
    // The first user explicitly attached two audio files *as files only*.
    let receipt = client
        .call(
            "POST",
            &route,
            Some(json!({"text":"", "files":[wav.id, mp3.id]})),
        )
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    assert!(model.checks.lock().unwrap().is_empty());
    assert!(chat.requests.lock().unwrap()[0].audio.is_empty());
    let selection = json!([mp3.id, wav.id]);
    let receipt = client.call("POST", &format!("/v1/conversations/{id}/steer"), Some(json!({
        "operationID":receipt["operationID"], "text":"listen", "files":[wav.id, text.id, mp3.id], "audio":selection
    }))).await.unwrap();
    let message = receipt["messageID"].as_str().unwrap();
    let more = json!([mp3.id, wav.id, extra.id]);
    assert_eq!(client.call("POST", &format!("/v1/conversations/{id}/steer"), Some(json!({
        "operationID":receipt["operationID"], "text":"too many together", "files":more, "audio":more
    }))).await.unwrap_err(), Error::Api(400));
    let pending = client.get(&id).await.unwrap().pending_input;
    assert_eq!(pending.len(), 1);
    assert_eq!(
        serde_json::to_value(&pending[0]).unwrap()["audio"],
        selection
    );
    release.cancel();
    assert_eq!(
        terminal(&client, &id).await.operation.unwrap().state,
        OperationState::Completed
    );
    assert_native(&chat.requests.lock().unwrap()[1], message, true);
    let disk =
        std::fs::read_to_string(profile.join("conversations").join(format!("{id}.json"))).unwrap();
    assert!(!disk.contains(&B64.encode(WAV)) && !disk.contains(&B64.encode(MP3)));
    let mut record: ConversationRecord = serde_json::from_str(&disk).unwrap();
    assert_eq!(record.version, 13);
    assert!(
        serde_json::to_value(&record.messages[0])
            .unwrap()
            .get("audio")
            .is_none()
    );
    record.version = 12;
    assert!(record.validate().is_err());

    let fork = client.fork(&id).await.unwrap();
    client.submit(&fork.id, "replay fork").await.unwrap();
    assert_eq!(
        terminal(&client, &fork.id).await.operation.unwrap().state,
        OperationState::Completed
    );
    assert_native(&chat.requests.lock().unwrap()[2], message, false);
    service.close().await.unwrap();
    let (service, client) = start(&profile, model).await;
    client.submit(&fork.id, "replay restored").await.unwrap();
    assert_eq!(
        terminal(&client, &fork.id).await.operation.unwrap().state,
        OperationState::Completed
    );
    assert_native(&chat.requests.lock().unwrap()[3], message, false);
    client.select_model(&id, "other/model").await.unwrap();
    let before = client.get(&id).await.unwrap();
    assert_eq!(
        client
            .call(
                "POST",
                &route,
                Some(json!({"text":"", "files":[wav.id], "audio":[wav.id]}))
            )
            .await
            .unwrap_err(),
        Error::Api(400)
    );
    assert_eq!(client.get(&id).await.unwrap(), before);
    client.submit(&id, "follow up").await.unwrap();
    assert_eq!(
        terminal(&client, &id).await.operation.unwrap().state,
        OperationState::Completed
    );
    {
        let requests = chat.requests.lock().unwrap();
        assert_eq!(requests.len(), 5);
        assert_eq!(requests[4].model, "other/model");
        assert!(requests[4].audio.is_empty());
        assert!(requests[4].messages.iter().any(|m| matches!(m, ContextMessage::User { text } if text.contains("Audio contents are unavailable"))));
    }
    // Capability can also change *after* admission. The fresh selection fails; it
    // must not reach stream as a text-only turn.
    client.select_model(&other, "changed/model").await.unwrap();
    client
        .call(
            "POST",
            &format!("/v1/conversations/{other}/turns"),
            Some(json!({"text":"", "files":[foreign.id], "audio":[foreign.id]})),
        )
        .await
        .unwrap();
    let op = terminal(&client, &other).await.operation.unwrap();
    assert_eq!(op.state, OperationState::Failed);
    assert!(op.error.unwrap().contains("does not accept native audio"));
    assert_eq!(chat.count(), 5);
    service.close().await.unwrap();
}

#[tokio::test]
async fn changing_model_during_capability_lookup_never_accepts_the_old_grant() {
    let root = tempfile::tempdir().unwrap();
    let entered = CancellationToken::new();
    let chat = FakeProvider::new(vec![]);
    let model = Arc::new(Model {
        chat: chat.clone(),
        checks: Default::default(),
        hold_check: Some(entered.clone()),
    });
    let (service, client) = start(&root.path().join("profile"), model).await;
    let id = client
        .create("listen/model", root.path().to_str().unwrap())
        .await
        .unwrap()
        .id;
    let wav = upload(&client, &id, "input.wav", WAV).await;
    let route = format!("/v1/conversations/{id}/turns");
    let caller = client.clone();
    let send = tokio::spawn(async move {
        caller
            .call(
                "POST",
                &route,
                Some(json!({"text":"", "files":[wav.id], "audio":[wav.id]})),
            )
            .await
    });
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    client.select_model(&id, "other/model").await.unwrap();
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(5), send)
            .await
            .unwrap()
            .unwrap()
            .unwrap_err(),
        Error::Api(409)
    );
    assert!(client.get(&id).await.unwrap().operation.is_none());
    assert_eq!(chat.count(), 0);
    service.close().await.unwrap();
}
