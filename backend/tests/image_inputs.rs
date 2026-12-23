use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::STANDARD};
use exec_agent::{Error, Result, core::*, images::ImageStore, tools::create_image_tools};
use futures_util::stream::BoxStream;
use serde_json::{Value, json};
use std::{fs, io::Cursor, path::Path, sync::Arc};
use tokio_util::sync::CancellationToken;

fn fixture(format: image::ImageFormat) -> Vec<u8> {
    let mut bytes = Cursor::new(Vec::new());
    image::DynamicImage::new_rgb8(2, 2)
        .write_to(&mut bytes, format)
        .unwrap();
    bytes.into_inner()
}

struct Provider(usize);
#[async_trait]
impl ChatProvider for Provider {
    fn supports_image_generation(&self) -> bool {
        true
    }
    fn max_image_generation_inputs(&self) -> usize {
        self.0
    }
    async fn generate_image(
        &self,
        input: ImageGeneration,
        _: CancellationToken,
    ) -> Result<GeneratedImage> {
        assert_eq!(input.input_images.len(), 2);
        for (reference, (mime, format)) in input.input_images.iter().zip([
            ("image/jpeg", image::ImageFormat::Jpeg),
            ("image/png", image::ImageFormat::Png),
        ]) {
            assert_eq!(reference.media_type, mime);
            assert_eq!(STANDARD.decode(&reference.base64).unwrap(), fixture(format));
        }
        Ok(GeneratedImage {
            bytes: fixture(image::ImageFormat::Jpeg),
        })
    }
    fn stream(&self, _: ProviderRequest) -> BoxStream<'static, Result<ProviderEvent>> {
        panic!("No inference")
    }
}
fn context(session: &Path) -> ToolContext {
    ToolContext {
        available_images: vec![],
        available_files: vec![],
        session_dir: session.to_owned(),
        shell_enabled: false,
        conversation_id: new_id(),
        capture_preview: None,
        operation_id: new_id(),
        call_id: new_id(),
        model: "test".into(),
        search_model: None,
        workspace: String::new(),
        cancel: CancellationToken::new(),
    }
}
fn arguments(inputs: Value) -> Arguments {
    json!({"prompt":"edit", "transparent_background":false, "input_images":inputs})
        .as_object()
        .unwrap()
        .clone()
}

#[tokio::test]
async fn ordered_paths_are_frozen_for_approval_and_output_keeps_a_native_reference() {
    let root = tempfile::tempdir().unwrap();
    let workspace = tempfile::tempdir().unwrap();
    let images = ImageStore::open(root.path().join("images")).await.unwrap();
    let mut ctx = context(root.path());
    ctx.workspace = workspace.path().display().to_string();
    fs::write(
        root.path().join("日本 1"),
        fixture(image::ImageFormat::Jpeg),
    )
    .unwrap();
    let local = workspace.path().join("plot.png");
    fs::write(&local, fixture(image::ImageFormat::Png)).unwrap();
    let tool = create_image_tools(Arc::new(Provider(2)), images.clone(), true).remove(0);
    let prepared = tool
        .prepare(
            arguments(json!(["$SESSION/日本 1", "plot.png"])),
            ctx.clone(),
        )
        .await
        .unwrap();
    let review = prepared.approval().unwrap();
    assert!(review.find("$SESSION/日本 1").unwrap() < review.find("plot.png").unwrap());
    let resource = prepared.resources().remove(0);
    fs::write(&local, b"later change").unwrap();
    let output = prepared.execute_output().await.unwrap();
    let Some(ToolDetails::Image { image, origin }) = output.details else {
        panic!("missing image")
    };
    assert_eq!(origin, "generated");
    assert_eq!(resource.id, image.id);
    assert_eq!(resource.call_id, ctx.call_id);
    assert_eq!(
        image.session_path(),
        format!("$SESSION/images/{}.jpg", image.id)
    );
    assert!(output.text.contains(&image.session_path()));
    assert!(!output.text.contains("asset:"));
    let saved = images
        .for_session(&ctx.conversation_id)
        .load(&image)
        .await
        .unwrap();
    assert_eq!(
        saved.base64,
        STANDARD.encode(fixture(image::ImageFormat::Jpeg))
    );
    assert_eq!(fs::read(local).unwrap(), b"later change");
}

#[tokio::test]
async fn invalid_inputs_fail_preparation_without_generation() {
    let root = tempfile::tempdir().unwrap();
    let images = ImageStore::open(root.path().join("images")).await.unwrap();
    let ctx = context(root.path());
    let png = fixture(image::ImageFormat::Png);
    fs::write(root.path().join("source.png"), &png).unwrap();
    fs::write(root.path().join("bad.png"), b"not an image").unwrap();
    fs::File::create(root.path().join("large.png"))
        .unwrap()
        .set_len((MAX_IMAGE_GENERATION_INPUT_BYTES - png.len() + 1) as u64)
        .unwrap();
    let tool = create_image_tools(Arc::new(Provider(2)), images.clone(), true).remove(0);
    for inputs in [
        json!("not an array"),
        json!([42]),
        json!(["missing.png"]),
        json!(["bad.png"]),
        json!(["$SESSION/../outside.png"]),
        json!(["file:///source.png"]),
        json!(["source.png", "source.png", "source.png"]),
    ] {
        assert!(tool.prepare(arguments(inputs), ctx.clone()).await.is_err());
    }
    let error = tool
        .prepare(arguments(json!(["source.png", "large.png"])), ctx.clone())
        .await
        .err()
        .unwrap();
    assert!(matches!(error, Error::Tool(text) if text.contains("32 MiB combined")));
    let unsupported = create_image_tools(Arc::new(Provider(0)), images, true).remove(0);
    assert!(
        unsupported
            .prepare(arguments(json!(["source.png"])), ctx.clone())
            .await
            .is_err()
    );
    for inputs in [Value::Null, json!([])] {
        assert!(
            unsupported
                .prepare(arguments(inputs), ctx.clone())
                .await
                .is_ok()
        );
    }
    // URL input must not cause network traffic while waiting for approval.
    let prepared = tool
        .prepare(
            arguments(json!(["https://example.com/image.jpg", "source.png"])),
            ctx.clone(),
        )
        .await
        .unwrap();
    assert!(
        prepared
            .approval()
            .unwrap()
            .contains("https://example.com/image.jpg")
    );
    ctx.cancel.cancel();
    assert!(matches!(
        prepared.execute_output().await,
        Err(Error::Cancelled)
    ));
}

#[test]
fn decoded_edit_budget_counts_padding_per_image() {
    // 32 MiB and 32 MiB + 1 have the same encoded length but different padding.
    let mut encoded = "A".repeat((32usize * 1024 * 1024).div_ceil(3) * 4 - 1);
    encoded.push('=');
    let mut request = ImageGeneration {
        prompt: "edit".into(),
        transparent_background: false,
        input_images: vec![ImageInput {
            media_type: "image/png".into(),
            base64: encoded,
        }],
    };
    assert!(request.validate().is_ok());
    let encoded = &mut request.input_images[0].base64;
    encoded.pop();
    encoded.push('A');
    assert!(request.validate().is_err());
    // Remove two decoded bytes and add a separately padded one-byte image.
    let encoded = &mut request.input_images[0].base64;
    encoded.truncate(encoded.len() - 2);
    encoded.push_str("==");
    request.input_images.push(ImageInput {
        media_type: "image/jpeg".into(),
        base64: "AA==".into(),
    });
    assert!(request.validate().is_ok());
    request.input_images[1].base64 = "AAA=".into();
    assert!(request.validate().is_err());
}
