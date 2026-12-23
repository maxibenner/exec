//! Read-only inspection. Neither the original file nor extracted content is published.
mod source;
use super::{media_decode as decoder, *};
use crate::{files::FileStore, images::ImageStore};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::json;
pub(super) use source::Source;
use std::{fs::File, io::Read};
use tokio_util::sync::CancellationToken;

struct Inspect {
    provider: Arc<dyn ChatProvider>,
    workspace: bool,
}

pub(crate) fn create_media_tool(
    provider: Arc<dyn ChatProvider>,
    _files: Arc<FileStore>,
    _images: Arc<ImageStore>,
    workspace: bool,
) -> Arc<dyn Tool> {
    Arc::new(Inspect {
        provider,
        workspace,
    })
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Modality {
    Frames,
    Audio,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    path: String,
    modalities: Option<Vec<Modality>>,
    start: Option<f64>,
    end: Option<f64>,
    fps: Option<f64>,
}

impl Request {
    fn image(&self) -> Result<()> {
        if self.modalities.is_some()
            || self.start.is_some()
            || self.end.is_some()
            || self.fps.is_some()
        {
            return Err(failure("For a still image specify only path."));
        }
        Ok(())
    }
    fn range(&self, info: &decoder::Info) -> Result<(f64, f64, Option<f64>, bool)> {
        let (frames, audio) = match (info.width > 0, self.modalities.as_deref()) {
            (true, Some([Modality::Frames])) => (true, false),
            (true, Some([Modality::Audio])) | (false, None) => (false, true),
            (true, Some([a, b])) if a != b => (true, true),
            (true, _) => {
                return Err(failure(
                    "Select video modalities: frames, audio or both, without duplicates.",
                ));
            }
            _ => return Err(failure("For standalone audio omit modalities and fps.")),
        };
        if audio && !info.has_audio {
            return Err(failure("There is no audio track. Request frames only."));
        }
        let (Some(start), Some(end)) = (self.start, self.end) else {
            return Err(failure("Specify both start and end in seconds."));
        };
        if !(start >= 0.0 && start < end && end <= info.duration) {
            return Err(failure("Require 0 <= start < end <= duration in seconds."));
        }
        let fps = match (frames, self.fps) {
            (false, None) => None,
            (true, Some(rate)) if rate.is_finite() && rate > 0.0 => Some(if info.fps > 0.0 {
                rate.min(info.fps)
            } else {
                rate
            }),
            _ => {
                return Err(failure(
                    "Specify positive fps for frames only. Fractional rates are supported.",
                ));
            }
        };
        Ok((start, end, fps, audio))
    }
}

#[derive(Clone, Copy)]
struct Inputs {
    images: bool,
    audio: bool,
}

impl Inputs {
    fn check(self, request: &Request) -> Result<()> {
        let (images, audio) = match request.modalities.as_deref() {
            Some(m) if !m.is_empty() => {
                (m.contains(&Modality::Frames), m.contains(&Modality::Audio))
            }
            Some(_) => return Err(failure("Select at least one video modality.")),
            None if request.start.is_some() || request.end.is_some() => (false, true),
            None => (true, false),
        };
        if images && !self.images {
            return Err(failure(
                "The selected model does not advertise image input.",
            ));
        }
        if audio && !self.audio {
            return Err(failure(
                "The selected model does not advertise audio input.",
            ));
        }
        Ok(())
    }

    fn definition(self, video: bool) -> ToolDefinition {
        let mut props =
            json!({"path":{"type":"string","description":"Local path or public HTTPS URL."}});
        let mut kinds = vec![];
        let mut modalities = vec![];
        if self.images {
            kinds.push("PNG/JPEG images (path only)");
            if video {
                kinds.push("video frames");
                modalities.push("frames");
                props["fps"] = json!({"type":"number","description":"Required only for frames. Positive frames per second, fractional allowed, capped at source FPS."});
            }
        }
        if self.audio {
            kinds.push(if video {
                "standalone audio (omit modalities)"
            } else {
                "whole WAV, MP3 or M4A tracks (start 0 and end at duration)"
            });
            if video {
                kinds.push("video soundtracks");
                modalities.push("audio");
            }
        }
        if video {
            props["modalities"] = json!({"type":"array","items":{"type":"string","enum":modalities},"description":"Required only for video. Select one or more distinct supported modalities."});
        }
        if video || self.audio {
            props["start"] = json!({"type":"number","minimum":0,"description":"Required for timed media, in seconds."});
            props["end"] = json!({"type":"number","description":"Required for timed media, exclusive, in seconds."});
        }
        let required: &[&str] = if self.images {
            &["path"]
        } else {
            &["path", "start", "end"]
        };
        let sampling = if video && self.images {
            " Prefer sparse sampling before detailed reads."
        } else {
            ""
        };
        ToolDefinition {
            name: "inspect_media".into(),
            description: format!(
                "Privately inspect: {}.{sampling} Only the next model response receives the media.",
                kinds.join(", ")
            ),
            parameters: schema(props, required),
        }
    }
}
impl Inspect {
    fn inputs(&self, model: &str) -> Inputs {
        let row = self.provider.advertised_model(model);
        Inputs {
            images: row.as_ref().and_then(|r| r.accepts_images) == Some(true),
            audio: row.and_then(|r| r.accepts_audio) == Some(true),
        }
    }
}

#[async_trait]
impl Tool for Inspect {
    fn availability(&self, context: &ToolContext) -> RuntimeToolAvailability {
        let inputs = self.inputs(&context.model);
        let available = inputs.images || inputs.audio;
        let reason = match (available, decoder::available()) {
            (true, true) => None,
            (_, false) => Some("Video requires FFmpeg and ffprobe.".into()),
            (false, true) => Some("Select a model with image or audio input.".into()),
        };
        RuntimeToolAvailability { available, reason }
    }
    fn definition(&self) -> ToolDefinition {
        Inputs {
            images: true,
            audio: true,
        }
        .definition(true)
    }
    fn contextual_definition(&self, context: &ToolContext) -> Option<ToolDefinition> {
        Some(self.inputs(&context.model).definition(decoder::available()))
    }
    async fn prepare(
        &self,
        args: Arguments,
        mut context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        let request: Request = serde_json::from_value(serde_json::Value::Object(args))
            .map_err(|e| failure(format!("Invalid inspect_media arguments: {e}")))?;
        self.inputs(&context.model).check(&request)?;
        if request.modalities.is_some() && !decoder::available() {
            return Err(failure("Video requires FFmpeg and ffprobe."));
        }
        if !self.workspace {
            context.workspace.clear();
        }
        let source = Source::resolve(&request.path, &context)?;
        Ok(Box::new(MediaRead {
            request,
            source,
            cancel: context.cancel,
        }))
    }
}

struct MediaRead {
    request: Request,
    source: Source,
    cancel: CancellationToken,
}
fn output(text: String, images: Vec<ImageInput>, audio: Vec<AudioInput>) -> ToolOutput {
    ToolOutput {
        text,
        details: None,
        media: Some(InspectionMedia { images, audio }),
    }
}
#[async_trait]
impl PreparedTool for MediaRead {
    fn approval(&self) -> Option<&str> {
        None
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        Ok(self.execute_output().await?.text)
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        let Self {
            request,
            source,
            cancel,
        } = *self;
        let media = source.open(&cancel).await?;
        let mut header = [0; 12];
        use std::os::unix::fs::FileExt;
        let count = media
            .file
            .read_at(&mut header, 0)
            .map_err(|e| failure(format!("Read media: {e}")))?;
        if matches!(
            image::guess_format(&header[..count]),
            Ok(image::ImageFormat::Png | image::ImageFormat::Jpeg)
        ) {
            request.image()?;
            let mut remaining = MAX_MESSAGE_IMAGE_BYTES;
            let (image, w, h) = media.image(&mut remaining, &cancel).await?;
            return Ok(output(
                format!("{} {w}×{h}", image.media_type),
                vec![image],
                vec![],
            ));
        }
        let result = inspect_timed(&media.file, &request, &cancel).await?;
        crate::check_cancel(&cancel)?;
        media.verify_read()?;
        Ok(result)
    }
}

async fn inspect_timed(
    file: &File,
    request: &Request,
    cancel: &CancellationToken,
) -> Result<ToolOutput> {
    // A validated whole audio file needs neither a decoder nor a transcode.
    if request.modalities.is_none()
        && request.fps.is_none()
        && file.metadata()?.len() <= MAX_MESSAGE_IMAGE_BYTES as u64
    {
        let copy = file.try_clone()?;
        let direct = blocking(move || {
            let mut data = Vec::new();
            copy.take(MAX_MESSAGE_IMAGE_BYTES as u64 + 1)
                .read_to_end(&mut data)?;
            Ok(["audio/wav", "audio/mpeg", "audio/mp4"]
                .into_iter()
                .find_map(|mime| AudioInput::duration(mime, &data).map(|duration| (mime, duration)))
                .map(|(mime, duration)| (mime, duration, data)))
        })
        .await?;
        if let Some((mime, duration, bytes)) = direct {
            if request.start == Some(0.0) && request.end == Some(duration) {
                return Ok(output(
                    format!("{mime}, duration: {duration}s; entire audio track."),
                    vec![],
                    vec![AudioInput::from_verified_bytes(mime, &bytes)?],
                ));
            }
            if !decoder::available() {
                return Err(failure(format!(
                    "Duration: {duration}s. Specify start 0 and end {duration} for the entire track, or install FFmpeg for segments."
                )));
            }
        }
    }
    let info = decoder::probe(file, cancel).await?;
    let mut text = format!("Duration: {}s; audio: {}", info.duration, info.has_audio);
    if info.width > 0 {
        text.push_str(&format!(
            "; {}×{}, source FPS: {}",
            info.width, info.height, info.fps
        ));
    }
    let (start, end, fps, audio) = request
        .range(&info)
        .map_err(|err| failure(format!("{text}. {err}")))?;
    let result = decoder::extract(file, &info, start, end, fps, audio, cancel).await?;
    if (fps.is_some() && result.frames.is_empty()) || (audio && result.audio.is_none()) {
        return Err(failure(format!(
            "{text}. Requested media not found in interval."
        )));
    }
    text.push_str(&format!(
        ". Interval [{start}, {end})s; audio requested: {audio}."
    ));
    if let Some(rate) = fps {
        let times = result
            .frames
            .iter()
            .map(|(t, _)| format!("{t:.6}"))
            .collect::<Vec<_>>()
            .join(", ");
        text.push_str(&format!(
            " {} frames at {rate} FPS; sample timestamps (seconds, in order): {times}",
            result.frames.len()
        ));
    }
    let images = result
        .frames
        .into_iter()
        .map(|(_, bytes)| ImageInput {
            media_type: "image/jpeg".into(),
            base64: STANDARD.encode(bytes),
        })
        .collect();
    let audio = result
        .audio
        .map(|bytes| AudioInput::from_verified_bytes("audio/wav", &bytes))
        .transpose()?
        .into_iter()
        .collect();
    Ok(output(text, images, audio))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    struct Catalog;
    impl ChatProvider for Catalog {
        fn advertised_model(&self, model: &str) -> Option<ChatModel> {
            let (images, audio) = match model {
                "a" => (true, false),
                "b" => (false, true),
                "c" => (true, true),
                "d" => (false, false),
                _ => return None,
            };
            Some(serde_json::from_value(json!({"id":model,"name":"fixture","acceptsImages":images,"acceptsAudio":audio})).unwrap())
        }
        fn stream(
            &self,
            _: ProviderRequest,
        ) -> futures_util::stream::BoxStream<'static, Result<ProviderEvent>> {
            panic!("no inference")
        }
    }
    fn request(mut v: Value) -> Request {
        v["path"] = json!("clip.mp4");
        serde_json::from_value(v).unwrap()
    }
    #[test]
    fn explicit_ranges_and_frame_rates() {
        let info = decoder::Info {
            duration: 20.,
            width: 100,
            height: 100,
            fps: 30.,
            has_audio: true,
        };
        for v in [
            json!({"start":0,"end":1,"fps":1}),
            json!({"modalities":["frames"],"start":0,"end":1}),
            json!({"modalities":["audio"],"end":1}),
            json!({"modalities":["audio"],"start":0}),
            json!({"modalities":["audio"],"start":0,"end":21}),
            json!({"modalities":["audio","audio"],"start":0,"end":1}),
            json!({"modalities":["audio"],"start":0,"end":1,"fps":1}),
        ] {
            assert!(request(v).range(&info).is_err());
        }
        let both = request(json!({"modalities":["frames","audio"],"start":1,"end":10,"fps":0.25}));
        assert_eq!(both.range(&info).unwrap(), (1., 10., Some(0.25), true));
        assert_eq!(
            request(json!({"modalities":["frames"],"start":0,"end":1,"fps":999}))
                .range(&info)
                .unwrap()
                .2,
            Some(30.)
        );
    }
    #[tokio::test]
    async fn catalog_projection_and_preflight_follow_current_model() {
        let root = tempfile::tempdir().unwrap();
        let tool = Inspect {
            provider: Arc::new(Catalog),
            workspace: false,
        };
        let context =
            |name: &str| ToolContext::idle(new_id(), name.into(), None, String::new(), None);
        for (name, expected) in [
            ("a", json!(["frames"])),
            ("b", json!(["audio"])),
            ("c", json!(["frames", "audio"])),
        ] {
            assert!(tool.available(&context(name)));
            let params = tool.inputs(name).definition(true).parameters;
            assert_eq!(
                params["properties"]["modalities"]["items"]["enum"],
                expected
            );
            assert_eq!(params["properties"].get("fps").is_some(), name != "b");
            let limited = tool.inputs(name).definition(false).parameters;
            assert_eq!(limited["required"][0], "path");
            for key in ["modalities", "fps"] {
                assert!(limited["properties"].get(key).is_none());
            }
        }
        for name in ["d", "unknown"] {
            assert!(!tool.available(&context(name)));
        }
        let wav = include_bytes!("../../tests/fixtures/audio/silence.wav");
        let path = "clip 1.wav";
        std::fs::write(root.path().join(path), wav).unwrap();
        let end = AudioInput::duration("audio/wav", wav).unwrap();
        let args = json!({"path":path,"start":0,"end":end,"modalities":null,"fps":null})
            .as_object()
            .unwrap()
            .clone();
        for name in ["a", "b"] {
            let mut ctx = context(name);
            ctx.session_dir = root.path().to_owned();
            let prepared = tool.prepare(args.clone(), ctx).await;
            if name == "a" {
                assert!(prepared.is_err());
            } else {
                let out = prepared.unwrap().execute_output().await.unwrap();
                assert_eq!(out.media.unwrap().audio[0].base64, STANDARD.encode(wav));
            }
        }
    }

    #[tokio::test]
    async fn inspection_reads_pixels_by_path_and_checks_urls_before_fetch() {
        let root = tempfile::tempdir().unwrap();
        let mut ctx = ToolContext::idle(new_id(), "a".into(), None, String::new(), None);
        ctx.session_dir = root.path().join("session");
        std::fs::create_dir(&ctx.session_dir).unwrap();
        let workspace = root.path().join("work");
        std::fs::create_dir(&workspace).unwrap();
        let mut bytes = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgb8(2, 1)
            .write_to(&mut bytes, image::ImageFormat::Png)
            .unwrap();
        for dir in [&ctx.session_dir, &workspace] {
            std::fs::write(dir.join("plot 例"), bytes.get_ref()).unwrap();
        }
        let tool = Inspect {
            provider: Arc::new(Catalog),
            workspace: true,
        };
        let args = |path: &str| json!({"path":path}).as_object().unwrap().clone();
        for path in ["plot 例", "$WORKSPACE/plot 例", "$SESSION/plot 例"] {
            let prepared = tool.prepare(args(path), ctx.clone()).await.unwrap();
            let out = prepared.execute_output().await.unwrap();
            assert!(out.details.is_none());
            assert_eq!(out.text, "image/png 2×1");
            assert_eq!(
                out.media.unwrap().images[0].base64,
                STANDARD.encode(bytes.get_ref())
            );
            ctx.workspace = workspace.display().to_string();
        }
        let link = workspace.join("link");
        std::os::unix::fs::symlink(ctx.session_dir.join("plot 例"), &link).unwrap();
        for path in [
            "link",
            "../session/plot 例",
            "https://127.0.0.1/image.png",
            "file:///outside",
        ] {
            assert!(
                tool.prepare(args(path), ctx.clone()).await.is_err(),
                "{path}"
            );
        }
        ctx.shell_enabled = true;
        let read = tool
            .prepare(args(link.to_str().unwrap()), ctx.clone())
            .await
            .unwrap();
        assert_eq!(read.execute().await.unwrap(), "image/png 2×1");
        let download = tool
            .prepare(args("https://example.com/image.png"), ctx.clone())
            .await
            .unwrap();
        ctx.cancel.cancel();
        assert!(matches!(download.execute().await, Err(Error::Cancelled)));
    }
}
