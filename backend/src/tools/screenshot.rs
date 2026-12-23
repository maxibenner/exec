use super::*;
use crate::{images::ImageStore, native::*};
struct Screenshot {
    native: Arc<NativeHub>,
    images: Arc<ImageStore>,
}
pub fn create_screenshot_tool(native: Arc<NativeHub>, images: Arc<ImageStore>) -> Arc<dyn Tool> {
    Arc::new(Screenshot { native, images })
}
struct Capture {
    native: Arc<NativeHub>,
    images: Arc<ImageStore>,
    frontend: String,
    action: NativeAction,
    context: ToolContext,
    image_id: Option<String>,
    approval: String,
}
#[async_trait]
impl Tool for Screenshot {
    fn availability(&self, context: &ToolContext) -> RuntimeToolAvailability {
        self.native
            .capture_availability(&context.conversation_id, context.capture_preview.as_ref())
    }
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "take_screenshot".into(),
            description: "List windows or save a screenshot to the session from the authorized frontend, not necessarily the backend host. Use list_windows to find a window ID. Manual mode asks once per conversation; OS permission may also be required. Do not retry failed, denied or interrupted captures without a new user request.".into(),
            parameters: schema(serde_json::json!({
                "target": {"type":"string","enum":["desktop","list_windows","window"]},
                "window_id": {"type":"integer","minimum":0,"description":"Use 0 except for window capture."}
            }), &["target", "window_id"]),
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(&args, &["target", "window_id"])?;
        let target = match string(&args, "target", 32)?.as_str() {
            "desktop" => CaptureTarget::Desktop,
            "list_windows" => CaptureTarget::ListWindows,
            "window" => CaptureTarget::Window,
            _ => return Err(failure("Invalid capture target.")),
        };
        let window = integer(&args, "window_id", 0, u32::MAX as u64, Some(0))? as u32;
        let action = NativeAction {
            target,
            annotations: None,
            window_id: if window == 0 { None } else { Some(window) },
        };
        action.validate()?;
        let frontend = self.native.bound_frontend(&context.conversation_id)?;
        let image_id = if action.target == CaptureTarget::ListWindows {
            None
        } else {
            Some(new_id())
        };
        let approval = format!(
            "Allow screen access for this conversation, including window titles and screenshots? First request: {:?}{}.",
            action.target,
            action
                .window_id
                .map(|id| format!(" (window {id})"))
                .unwrap_or_default()
        );
        Ok(Box::new(Capture {
            native: self.native.clone(),
            images: self.images.clone(),
            frontend,
            action,
            context,
            image_id,
            approval,
        }))
    }
}
#[async_trait]
impl PreparedTool for Capture {
    fn approval(&self) -> Option<&str> {
        if self.native.approved(&self.context.conversation_id) {
            None
        } else {
            Some(&self.approval)
        }
    }
    fn approval_granted(&self) -> Result<()> {
        self.native
            .approve(&self.context.conversation_id, &self.frontend)
    }
    fn resources(&self) -> Vec<ResourceRef> {
        self.image_id
            .iter()
            .map(|id| ResourceRef {
                id: id.clone(),
                call_id: self.context.call_id.clone(),
                kind: ResourceKind::Image,
            })
            .collect()
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        Ok(self.execute_output().await?.text)
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        let result = self
            .native
            .request(self.frontend, self.action, &self.context)
            .await?;
        crate::check_cancel(&self.context.cancel)?;
        match result {
            NativePayload::Windows { windows } => {
                let text = serde_json::to_string(&windows)?;
                Ok(ToolOutput {
                    media: None,
                    text,
                    details: Some(ToolDetails::Windows { windows }),
                })
            }
            NativePayload::Image { base64 } => {
                let bytes = crate::images::decode_base64(&base64)?;
                let image = self
                    .images
                    .for_session(&self.context.conversation_id)
                    .put(
                        self.image_id.ok_or(Error::Internal)?,
                        "Screenshot".into(),
                        bytes,
                    )
                    .await?;
                let text = format!(
                    "Screenshot: {} ({}×{})",
                    image.session_path(),
                    image.width,
                    image.height
                );
                Ok(ToolOutput {
                    media: None,
                    text,
                    details: Some(ToolDetails::Image {
                        image,
                        origin: "screenshot".into(),
                    }),
                })
            }
            NativePayload::Annotated => Err(Error::Internal),
            NativePayload::Failed => Err(failure(
                "Native capture failed or OS permission was denied.",
            )),
        }
    }
}
