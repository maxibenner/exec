//! A projection-aware fake verifies *which* managed files are opened, not just output text.
use super::*;
use async_trait::async_trait;
use exec_agent::Result;
use futures_util::stream::BoxStream;
use serde_json::Value;
use std::sync::{Arc, Mutex};

struct Replay {
    chat: Arc<FakeProvider>,
    compacted: Mutex<Option<ProviderRequest>>,
}
#[async_trait]
impl ChatProvider for Replay {
    fn audio_account(&self, _: &str) -> Option<String> {
        Some("synthetic".into())
    }
    async fn audio_grant(&self, _: &str, _: CancellationToken) -> Result<Option<String>> {
        Ok(Some("synthetic".into()))
    }
    async fn accepts_images(&self, _: &str, _: CancellationToken) -> Result<bool> {
        Ok(true)
    }
    fn image_context_indices(&self, request: &ProviderRequest) -> Result<Vec<usize>> {
        Ok((1..request.messages.len()).collect()) // First turn covered by opaque context.
    }
    fn compaction_image_context_indices(&self, _: &ProviderRequest) -> Result<Vec<usize>> {
        Ok(vec![1])
    }
    fn supports_compaction(&self, _: &str) -> bool {
        true
    }
    async fn compact(&self, request: ProviderRequest) -> Result<Value> {
        *self.compacted.lock().unwrap() = Some(request);
        Ok(json!({"checkpoint":"synthetic"}))
    }
    fn stream(&self, request: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        self.chat.stream(request)
    }
}
#[derive(Default)]
struct Reader {
    opened: Mutex<Vec<String>>,
    hold: Option<CancellationToken>,
}
#[async_trait]
impl AudioReader for Reader {
    async fn load_audio(&self, file: &FileRef) -> Result<AudioInput> {
        self.opened.lock().unwrap().push(file.id.clone());
        if let Some(entered) = &self.hold {
            entered.cancel();
            std::future::pending::<()>().await;
        }
        Ok(AudioInput {
            media_type: "audio/wav".into(),
            base64: B64.encode(&file.id),
        })
    }
}
#[async_trait]
impl ImageReader for Reader {
    async fn load(&self, image: &ImageRef) -> Result<ImageInput> {
        Ok(ImageInput {
            media_type: image.media_type.clone(),
            base64: B64.encode(b"fixture"),
        })
    }
}
fn file() -> FileRef {
    let id = new_id();
    FileRef {
        media: None,
        byte_count: id.len(),
        id,
        name: "input.wav".into(),
        path: "$SESSION/inputs/input.wav".into(),
        sha256: "0".repeat(64),
    }
}
fn restore(provider: Arc<Replay>, reader: Arc<Reader>) -> (Arc<Conversation>, Vec<String>) {
    let mut record = support::conversation(provider.clone(), vec![]).record();
    record.version = 13;
    record.configuration.as_mut().unwrap().instructions_frozen = true;
    record.operation = Some(Operation {
        id: new_id(),
        kind: None,
        state: OperationState::Completed,
        error: None,
    });
    let mut all = vec![];
    for (count, text) in [(1, "covered"), (1, "old"), (2, "recent")] {
        let files: Vec<_> = (0..count).map(|_| file()).collect();
        let ids: Vec<_> = files.iter().map(|f| f.id.clone()).collect();
        record.resources.extend(ids.iter().map(|id| ResourceRef {
            id: id.clone(),
            call_id: String::new(),
            kind: ResourceKind::File,
        }));
        // Each group fits. The older image and audio together exhaust the shared
        // 32 MiB budget despite all the clips together being fewer than four.
        let images = if text == "old" {
            let image = ImageRef {
                id: new_id(),
                name: "large.png".into(),
                width: 1,
                height: 1,
                byte_count: 32 * 1024 * 1024 - files[0].byte_count,
                media_type: "image/png".into(),
                sha256: "1".repeat(64),
            };
            record.resources.push(ResourceRef {
                id: image.id.clone(),
                call_id: String::new(),
                kind: ResourceKind::Image,
            });
            vec![image]
        } else {
            vec![]
        };
        all.extend(ids.iter().cloned());
        record.messages.push(Message::User {
            id: new_id(),
            text: text.into(),
            images,
            files,
            audio_account: Some("synthetic".into()),
            audio: ids,
            paste_ranges: vec![],
        });
    }
    let mut options = support::options(provider, vec![]);
    options.images = Some(reader.clone());
    options.audio = Some(reader);
    (Conversation::new(options, Some(record)).unwrap(), all)
}

#[tokio::test]
async fn effective_compaction_chat_and_investigation_open_only_budgeted_files() {
    let chat = FakeProvider::new(vec![support::answer(), support::answer()]);
    let provider = Arc::new(Replay {
        chat: chat.clone(),
        compacted: Mutex::default(),
    });
    let reader = Arc::new(Reader::default());
    let (c, ids) = restore(provider.clone(), reader.clone());
    assert_eq!(
        support::complete(c.compact().unwrap()).await.state,
        OperationState::Completed
    );
    assert_eq!(*reader.opened.lock().unwrap(), ids[1..2]);
    assert_eq!(
        provider.compacted.lock().unwrap().as_ref().unwrap().audio[&1][0].base64,
        B64.encode(&ids[1])
    );
    reader.opened.lock().unwrap().clear();
    assert_eq!(
        support::complete(c.submit("continue".into()).unwrap())
            .await
            .state,
        OperationState::Completed
    );
    let before = c.record();
    c.investigate("quote", "question?", CancellationToken::new())
        .await
        .unwrap();
    assert_eq!(c.record(), before);
    assert_eq!(
        *reader.opened.lock().unwrap(),
        [ids[2..].to_vec(), ids[2..].to_vec()].concat()
    );
    for r in chat.requests.lock().unwrap().iter() {
        assert!(r.images.is_empty());
        assert_eq!(r.audio.keys().copied().collect::<Vec<_>>(), [2]);
        assert!(
            matches!(&r.messages[1], ContextMessage::User {text} if text.contains("Older audio contents omitted"))
        );
    }
    assert!(
        !serde_json::to_string(&before)
            .unwrap()
            .contains("audio contents omitted")
    );
}

#[tokio::test]
async fn corrupt_selection_fails_its_turn_but_does_not_poison_later_requests() {
    let root = support::directory();
    let chat = FakeProvider::new(vec![support::answer(), support::answer()]);
    let provider = Arc::new(Replay {
        chat: chat.clone(),
        compacted: Mutex::default(),
    });
    let service = start_persistent_service(
        root.path().join("profile").as_path(),
        provider,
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
    let id = client
        .create("fake", root.path().to_str().unwrap())
        .await
        .unwrap()
        .id;
    client.submit(&id, "covered").await.unwrap(); // Fake projection skips row zero.
    assert_eq!(
        terminal(&client, &id).await.operation.unwrap().state,
        OperationState::Completed
    );
    let good = upload(
        &client,
        &id,
        "good.wav",
        include_bytes!("../fixtures/audio/silence.wav"),
    )
    .await;
    let bad = upload(&client, &id, "corrupt.wav", b"not audio").await;
    let files = [good.id, bad.id];
    let receipt = client
        .call(
            "POST",
            &format!("/v1/conversations/{id}/turns"),
            Some(json!({"text":"listen", "files":files, "audio":files})),
        )
        .await
        .unwrap();
    let failed = terminal(&client, &id).await;
    assert_eq!(failed.operation.unwrap().state, OperationState::Failed);
    assert_eq!(chat.count(), 1, "never send a partial new selection");

    // A terminal checkpoint can be observed while the runner is still finishing.
    // Only 409 is safe to retry: it means the follow-up was not accepted.
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match client.submit(&id, "follow up").await {
                Err(exec_agent::Error::Api(409)) => {
                    tokio::time::sleep(Duration::from_millis(5)).await
                }
                result => break result,
            }
        }
    })
    .await
    .unwrap()
    .unwrap();
    let completed = terminal(&client, &id).await;
    assert_eq!(
        completed.operation.unwrap().state,
        OperationState::Completed
    );
    assert!(completed.messages.starts_with(&failed.messages));
    {
        let requests = chat.requests.lock().unwrap();
        assert_eq!(requests.len(), 2);
        let followup = &requests[1];
        let row = followup
            .message_ids
            .iter()
            .position(|id| id == receipt["messageID"].as_str().unwrap())
            .unwrap();
        assert!(
            matches!(&followup.messages[row], ContextMessage::User { text } if text.contains("Do not claim to have heard"))
        );
        assert!(
            followup.audio.is_empty(),
            "the good clip cannot stand in for the whole historical group"
        );
    }
    service.close().await.unwrap();
}

#[tokio::test]
async fn cancellation_during_audio_read_does_not_send_or_retry() {
    let chat = FakeProvider::new(vec![]);
    let provider = Arc::new(Replay {
        chat: chat.clone(),
        compacted: Mutex::default(),
    });
    let entered = CancellationToken::new();
    let reader = Arc::new(Reader {
        opened: Mutex::default(),
        hold: Some(entered.clone()),
    });
    let (c, _) = restore(provider, reader.clone());
    let run = c.submit("continue".into()).unwrap();
    tokio::time::timeout(Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    assert!(c.cancel(&run.operation_id));
    assert_eq!(
        support::complete(run).await.state,
        OperationState::Interrupted
    );
    assert_eq!(reader.opened.lock().unwrap().len(), 1);
    assert_eq!(chat.count(), 0);
}
