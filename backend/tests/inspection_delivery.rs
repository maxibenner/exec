//! Real runner and media validation, synthetic tool and model. No credentials or I/O.
mod support;

use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::STANDARD};
use exec_agent::{Result, core::*};
use futures_util::stream::BoxStream;
use std::sync::Arc;
use support::*;
use tokio_util::sync::CancellationToken;

struct Inspect(usize);
#[async_trait]
impl Tool for Inspect {
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "inspect_media".into(),
            description: "Read clip".into(),
            parameters: serde_json::json!({"type":"object"})
                .as_object()
                .unwrap()
                .clone(),
        }
    }
    async fn prepare(&self, _: Arguments, _: ToolContext) -> Result<Box<dyn PreparedTool>> {
        Ok(Box::new(Sample {
            frames: self.0,
            audio: vec![AudioInput {
                media_type: "audio/wav".into(),
                base64: audio(),
            }],
        }))
    }
}
fn audio() -> String {
    STANDARD.encode(include_bytes!("fixtures/audio/silence.wav"))
}
fn frame() -> String {
    let mut bytes = std::io::Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 2)
        .write_to(&mut bytes, image::ImageFormat::Png)
        .unwrap();
    STANDARD.encode(bytes.into_inner())
}
struct Sample {
    frames: usize,
    audio: Vec<AudioInput>,
}
#[async_trait]
impl PreparedTool for Sample {
    fn approval(&self) -> Option<&str> {
        None
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        unreachable!()
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        Ok(ToolOutput {
            text: "Clip metadata".into(),
            details: None,
            media: Some(InspectionMedia {
                images: vec![
                    ImageInput {
                        media_type: "image/png".into(),
                        base64: frame()
                    };
                    self.frames
                ],
                audio: self.audio,
            }),
        })
    }
}
struct Model {
    chat: Arc<FakeProvider>,
    switched: CancellationToken,
    hold: Option<CancellationToken>,
    audio: bool,
}
impl Model {
    fn new(responses: Vec<Script>) -> Self {
        let inspect = ProviderEvent::ToolCall(ToolCall {
            id: "clip".into(),
            name: "inspect_media".into(),
            arguments: Arguments::new(),
        });
        let mut scripts = vec![response(vec![inspect, ProviderEvent::Done])];
        scripts.extend(responses);
        Self::scripted(scripts)
    }
    fn scripted(scripts: Vec<Script>) -> Self {
        Self {
            chat: FakeProvider::new(scripts),
            switched: CancellationToken::new(),
            hold: None,
            audio: true,
        }
    }
}
#[async_trait]
impl ChatProvider for Model {
    fn audio_account(&self, _: &str) -> Option<String> {
        Some(
            if self.switched.is_cancelled() {
                "other"
            } else {
                "original"
            }
            .into(),
        )
    }
    async fn audio_grant(&self, model: &str, _: CancellationToken) -> Result<Option<String>> {
        if let Some(entered) = &self.hold {
            entered.cancel();
            std::future::pending::<()>().await;
        }
        Ok(if self.audio {
            self.audio_account(model)
        } else {
            None
        })
    }
    async fn accepts_images(&self, _: &str, _: CancellationToken) -> Result<bool> {
        Ok(true)
    }
    fn stream(&self, request: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        self.chat.stream(request)
    }
}
fn result(request: &ProviderRequest) -> (usize, &str) {
    request
        .messages
        .iter()
        .enumerate()
        .find_map(|(i, m)| match m {
            ContextMessage::Tool { call_id, text, .. } if call_id == "clip" => {
                Some((i, text.as_str()))
            }
            _ => None,
        })
        .unwrap()
}
fn no_media(request: &ProviderRequest) {
    assert!(
        request.audio.is_empty()
            && request.images.is_empty()
            && request.audio_admissions.is_empty()
    );
}

#[tokio::test]
async fn only_private_show_file_results_deliver_transient_frames() {
    // Deliberately return media for both modes to check the runner's boundary.
    struct Preview;
    #[async_trait]
    impl Tool for Preview {
        fn definition(&self) -> ToolDefinition {
            exec_agent::tools::create_show_file_tool(true).definition()
        }
        async fn prepare(&self, _: Arguments, _: ToolContext) -> Result<Box<dyn PreparedTool>> {
            Ok(Box::new(Sample {
                frames: 1,
                audio: vec![],
            }))
        }
    }
    let preview = |mode: &str| {
        ProviderEvent::ToolCall(ToolCall {
            id: mode.into(),
            name: "show_file".into(),
            arguments: Arguments::from_iter([
                ("mode".into(), mode.into()),
                ("path".into(), "deck".into()),
            ]),
        })
    };
    let model = Arc::new(Model::scripted(vec![
        response(vec![
            preview("show"),
            preview("inspect"),
            ProviderEvent::Done,
        ]),
        answer(),
        answer(),
    ]));
    let c = conversation(model.clone(), vec![Arc::new(Preview)]);
    for input in ["preview", "continue"] {
        assert_eq!(
            complete(c.submit(input.into()).unwrap()).await.state,
            OperationState::Completed
        );
    }
    let record = c.record();
    record.validate().unwrap();
    assert!(!serde_json::to_string(&record).unwrap().contains(&frame()));
    let requests = model.chat.requests.lock().unwrap();
    let request = &requests[1];
    assert_eq!(
        request.tools[0].parameters["properties"]["mode"]["enum"],
        serde_json::json!(["show", "inspect"])
    );
    assert_eq!(request.images.len(), 1);
    let (&index, frames) = request.images.iter().next().unwrap();
    assert!(
        matches!(&request.messages[index], ContextMessage::Tool { call_id, .. } if call_id == "inspect")
    );
    assert_eq!(frames[0].base64, frame());
    assert_eq!(
        request.audio_admissions[&request.message_ids[index]].account,
        "original"
    );
    no_media(&requests[2]);
}

#[tokio::test]
async fn only_the_next_decision_receives_media() {
    let model = Arc::new(Model::new(vec![
        response(vec![ProviderEvent::Continue]),
        answer(),
        answer(),
    ]));
    let c = conversation(model.clone(), vec![Arc::new(Inspect(32))]);
    for text in ["inspect", "another turn"] {
        assert_eq!(
            complete(c.submit(text.into()).unwrap()).await.state,
            OperationState::Completed
        );
    }
    let record = c.record();
    record.validate().unwrap();
    let saved = serde_json::to_string(&record).unwrap();
    assert!(!saved.contains(&audio()) && !saved.contains(&frame()));
    let requests = model.chat.requests.lock().unwrap();
    assert_eq!(requests.len(), 4);
    {
        let request = &requests[1];
        let (i, text) = result(request);
        assert_eq!(text, "Clip metadata");
        assert_eq!(request.audio[&i][0].base64, audio());
        assert_eq!(request.images[&i].len(), 32);
        assert_eq!(request.images[&i][0].base64, frame());
        let grant = &request.audio_admissions[&request.message_ids[i]];
        assert_eq!(grant.account, "original");
        assert!(!grant.required);
    }
    no_media(&requests[2]);
    no_media(&requests[3]);
}

#[tokio::test]
async fn reports_unsupported_audio_without_applying_attachment_count_to_frames() {
    let mut model = Model::new(vec![answer()]);
    model.audio = false;
    let model = Arc::new(model);
    let c = conversation(model.clone(), vec![Arc::new(Inspect(601))]);
    assert_eq!(
        complete(c.submit("inspect".into()).unwrap()).await.state,
        OperationState::Completed
    );
    let requests = model.chat.requests.lock().unwrap();
    let (i, text) = result(&requests[1]);
    assert!(requests[1].audio.is_empty());
    assert_eq!(requests[1].images[&i].len(), 601);
    assert!(
        text.contains("audio clips") && text.contains("omitted") && !text.contains("image frames")
    );
    assert!(
        c.record()
            .messages
            .iter()
            .any(|m| m.text() == "Clip metadata")
    );
}

#[tokio::test]
async fn failed_delivery_is_not_resent_to_a_replacement_account() {
    let switched = CancellationToken::new();
    let signal = switched.clone();
    let mut model = Model::new(vec![
        script(move |_| {
            signal.cancel();
            Box::pin(futures_util::stream::empty())
        }),
        answer(),
    ]);
    model.switched = switched;
    let model = Arc::new(model);
    let c = conversation(model.clone(), vec![Arc::new(Inspect(1))]);
    assert_eq!(
        complete(c.submit("inspect".into()).unwrap()).await.state,
        OperationState::Failed
    );
    assert_eq!(model.chat.count(), 2);
    assert_eq!(
        complete(c.submit("new turn".into()).unwrap()).await.state,
        OperationState::Completed
    );
    let requests = model.chat.requests.lock().unwrap();
    assert!(!requests[1].audio.is_empty() && !requests[1].images.is_empty());
    no_media(&requests[2]);
    assert_eq!(result(&requests[2]).1, "Clip metadata");
}

#[tokio::test]
async fn cancelling_during_capability_lookup_drops_the_pending_batch() {
    let mut model = Model::new(vec![answer()]);
    let entered = CancellationToken::new();
    model.hold = Some(entered.clone());
    let model = Arc::new(model);
    let c = conversation(model.clone(), vec![Arc::new(Inspect(1))]);
    let run = c.submit("inspect".into()).unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), entered.cancelled())
        .await
        .unwrap();
    assert!(c.cancel(&run.operation_id));
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(
        complete(c.submit("continue".into()).unwrap()).await.state,
        OperationState::Completed
    );
    let requests = model.chat.requests.lock().unwrap();
    assert_eq!(requests.len(), 2);
    no_media(&requests[1]);
}
