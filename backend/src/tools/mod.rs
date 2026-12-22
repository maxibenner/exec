mod annotations;
pub(crate) use annotations::create_annotation_tool;
mod delegation;
pub(crate) use delegation::create_delegate_tool;
mod edit_diff;
mod fetch;
mod files;
pub use fetch::{create_fetch_tool, create_fetch_tool_with};
mod html;
mod inspect_html;
mod media;
mod media_decode;
pub(crate) use media::{create_media_tool, video_metadata};
mod provider_search;
mod shell;
pub use inspect_html::create_inspect_file_tool;
mod wait;
mod workspace;
use crate::{Error, Result, core::*};
use async_trait::async_trait;
pub use files::create_file_tools;
pub(crate) use files::create_persistent_file_tools;
use futures_util::future::BoxFuture;
pub use html::{
    HtmlSnapshot, authorized_html_snapshot, create_html_tools, create_illustration_tool,
    create_show_file_tool,
};
pub use provider_search::create_provider_tools;
pub use shell::{create_logged_shell_tool, create_shell_tool};
use std::sync::Arc;
pub use wait::create_wait_tool;
pub use workspace::revision;

pub fn create_workspace_tools() -> Vec<Arc<dyn Tool>> {
    let mut tools = create_file_tools();
    tools.push(create_shell_tool());
    tools
}
struct Action {
    resources: Vec<ResourceRef>,
    details: Option<ToolDetails>,
    approval: Option<String>,
    execute: Box<dyn FnOnce() -> BoxFuture<'static, Result<String>> + Send>,
}
#[async_trait]
impl PreparedTool for Action {
    fn details(&self) -> Option<ToolDetails> {
        self.details.clone()
    }
    fn resources(&self) -> Vec<ResourceRef> {
        self.resources.clone()
    }
    fn approval(&self) -> Option<&str> {
        self.approval.as_deref()
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        (self.execute)().await
    }
}
fn failure(text: impl Into<String>) -> Error {
    Error::Tool(text.into())
}
fn fields(args: &Arguments, allowed: &[&str]) -> Result<()> {
    if args.keys().any(|k| !allowed.contains(&k.as_str())) {
        return Err(failure("Unexpected tool argument."));
    }
    Ok(())
}
fn string(args: &Arguments, key: &str, limit: usize) -> Result<String> {
    args.get(key)
        .and_then(|v| v.as_str())
        .filter(|s| !s.contains('\0') && s.len() <= limit)
        .map(str::to_owned)
        .ok_or_else(|| {
            failure(format!(
                "{key} must be a string without NUL bytes, at most {limit} UTF-8 bytes."
            ))
        })
}
fn integer(args: &Arguments, key: &str, min: u64, max: u64, fallback: Option<u64>) -> Result<u64> {
    let value = match args.get(key) {
        None => fallback,
        Some(v) => v.as_u64(),
    };
    value
        .filter(|&v| v >= min && v <= max)
        .ok_or_else(|| failure(format!("{key} must be an integer between {min} and {max}.")))
}
fn schema(properties: serde_json::Value, required: &[&str]) -> Arguments {
    serde_json::json!({"type":"object","properties":properties,"required":required,"additionalProperties":false}).as_object().unwrap().clone()
}
async fn blocking<T: Send + 'static>(
    action: impl FnOnce() -> Result<T> + Send + 'static,
) -> Result<T> {
    tokio::task::spawn_blocking(action)
        .await
        .map_err(|_| Error::Internal)?
}

mod images;
pub use images::create_image_tools;

mod screenshot;
pub use screenshot::create_screenshot_tool;
