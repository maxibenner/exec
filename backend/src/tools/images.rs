use super::{media::Source, *};
use crate::images::ImageStore;
struct GenerateImage {
    workspace: bool,
    provider: Arc<dyn ChatProvider>,
    images: Arc<ImageStore>,
}
pub fn create_image_tools(
    provider: Arc<dyn ChatProvider>,
    images: Arc<ImageStore>,
    workspace: bool,
) -> Vec<Arc<dyn Tool>> {
    if provider.supports_image_generation() {
        vec![Arc::new(GenerateImage {
            provider,
            images,
            workspace,
        })]
    } else {
        vec![]
    }
}
struct PreparedImage {
    provider: Arc<dyn ChatProvider>,
    images: Arc<ImageStore>,
    id: String,
    input: ImageGeneration,
    downloads: Vec<(usize, String)>,
    remaining: usize,
    context: ToolContext,
    approval: String,
}
#[async_trait]
impl Tool for GenerateImage {
    fn availability(&self, _: &ToolContext) -> RuntimeToolAvailability {
        if self.provider.image_generation_available() {
            RuntimeToolAvailability::available()
        } else {
            RuntimeToolAvailability::unavailable("Connect an image provider.")
        }
    }
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "generate_image".into(),
            description: "Generate or edit one image on request. Sends the prompt and optional reference images to the image provider and uses its quota. Saves a new session file and displays it automatically.".into(),
            parameters: schema(
                serde_json::json!({
                    "prompt": {"type": "string"},
                    "transparent_background": {"type": "boolean"},
                    "input_images": {
                        "type": "array", "items": {"type": "string"},
                        "maxItems": self.provider.max_image_generation_inputs(),
                        "description": "Ordered PNG/JPEG paths or public HTTPS URLs. Up to 32 megapixels each, 32 MiB combined. Omit for text-only generation."
                    }
                }),
                &["prompt", "transparent_background"],
            ),
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        mut context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        if !self.workspace {
            context.workspace.clear();
            context.shell_enabled = false;
        }
        #[derive(serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Request {
            prompt: String,
            transparent_background: bool,
            input_images: Option<Vec<String>>,
        }
        let args: Request = serde_json::from_value(serde_json::Value::Object(args))
            .map_err(|e| failure(format!("Invalid generate_image arguments: {e}")))?;
        let sources = args.input_images.unwrap_or_default();
        let limit = self.provider.max_image_generation_inputs();
        if sources.len() > limit {
            return Err(failure(format!(
                "The selected image provider accepts at most {limit} input images."
            )));
        }
        let mut input = ImageGeneration {
            prompt: args.prompt,
            transparent_background: args.transparent_background,
            input_images: Vec::with_capacity(sources.len()),
        };
        input.validate()?;
        let mut remaining = MAX_IMAGE_GENERATION_INPUT_BYTES;
        let mut downloads = vec![];
        for (index, path) in sources.iter().enumerate() {
            // Freeze local bytes for review, but don't contact a server before approval.
            match Source::resolve(path, &context)? {
                Source::Url(url) => downloads.push((index, url)),
                Source::Local(file) => {
                    let (image, _, _) = file.image(&mut remaining, &context.cancel).await?;
                    input.input_images.push(image);
                }
            }
        }
        let provider = self
            .provider
            .image_generation_provider_id()
            .unwrap_or_else(|| "the selected image provider".into());
        let references = if sources.is_empty() {
            String::new()
        } else {
            format!(
                "\nReference images sent to {provider} (in order):\n{}\n",
                serde_json::to_string(&sources)?
            )
        };
        let approval = format!(
            "Generate an image using {provider}'s image quota.{references}\nPrompt:\n{}",
            input.prompt
        );
        Ok(Box::new(PreparedImage {
            provider: self.provider.clone(),
            images: self.images.clone(),
            id: new_id(),
            input,
            downloads,
            remaining,
            context,
            approval,
        }))
    }
}
#[async_trait]
impl PreparedTool for PreparedImage {
    fn approval(&self) -> Option<&str> {
        Some(&self.approval)
    }
    fn resources(&self) -> Vec<ResourceRef> {
        vec![ResourceRef {
            id: self.id.clone(),
            call_id: self.context.call_id.clone(),
            kind: ResourceKind::Image,
        }]
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        Ok(self.execute_output().await?.text)
    }
    async fn execute_output(mut self: Box<Self>) -> Result<ToolOutput> {
        let cancel = &self.context.cancel;
        // Insert in ascending original index order, including for mixed local/URL edits.
        for (index, url) in self.downloads {
            let file = Source::Url(url).open(cancel).await?;
            let (image, _, _) = file.image(&mut self.remaining, cancel).await?;
            self.input.input_images.insert(index, image);
        }
        self.input.validate()?;
        crate::check_cancel(cancel)?;
        let generated = self
            .provider
            .generate_image(self.input, cancel.clone())
            .await?;
        crate::check_cancel(cancel)?;
        let image = self
            .images
            .for_session(&self.context.conversation_id)
            .put(self.id, "Generated image".into(), generated.bytes)
            .await?;
        let text = format!(
            "Generated image: {} ({}×{}, {})",
            image.session_path(),
            image.width,
            image.height,
            image.media_type
        );
        Ok(ToolOutput {
            media: None,
            text,
            details: Some(ToolDetails::Image {
                image,
                origin: "generated".into(),
            }),
        })
    }
}
