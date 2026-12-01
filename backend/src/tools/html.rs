use super::*;
use crate::{
    check_cancel,
    files::{FileStore, PreparedFile},
};
use serde_json::json;

/// A verified immutable snapshot, with no host path or internal asset ID.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HtmlSnapshot {
    pub name: String,
    pub revision: String,
    pub source: String,
}

/// Read the latest completed, owned write in this runtime context. An optional
/// revision is a precondition on the *current* revision, not a history lookup.
pub async fn authorized_html_snapshot(
    files: &FileStore,
    context: &ToolContext,
    name: &str,
    revision: Option<&str>,
) -> Result<HtmlSnapshot> {
    check_cancel(&context.cancel)?;
    if !valid_html_name(name) {
        return Err(failure("Use a single safe .html basename."));
    }
    let draft = context
        .html_drafts
        .current(name)
        .ok_or_else(|| failure("No HTML draft with that name in this conversation."))?;
    if revision.is_some_and(|r| r != draft.revision) {
        return Err(stale());
    }
    let source = files
        .load_html(draft.clone())
        .await
        .map_err(|_| failure("HTML draft is unreadable or failed integrity checks."))?;
    check_cancel(&context.cancel)?;
    Ok(HtmlSnapshot {
        name: draft.name.clone(),
        revision: draft.revision.clone(),
        source,
    })
}
fn stale() -> Error {
    failure("HTML revision mismatch. Use read_html to get the current revision.")
}

#[derive(Clone, Copy)]
enum Mode {
    Write,
    Read,
    Show,
}
struct HtmlTool(Mode, Arc<FileStore>);
pub fn create_html_tools(files: Arc<FileStore>) -> Vec<Arc<dyn Tool>> {
    [Mode::Write, Mode::Read, Mode::Show]
        .into_iter()
        .map(|m| Arc::new(HtmlTool(m, files.clone())) as Arc<dyn Tool>)
        .collect()
}

#[async_trait]
impl Tool for HtmlTool {
    fn definition(&self) -> ToolDefinition {
        let name = json!({"type":"string","description":"A single ASCII .html basename starting with a letter or digit; use only letters, digits, dot, underscore and hyphen.","maxLength":255});
        let revision = json!({"type":"string","pattern":"^[0-9a-f]{64}$"});
        let (tool, desc, parameters) = match self.0 {
            Mode::Write => (
                "write_html",
                concat!(
                    "Save a private conversation draft without displaying it. Supply an entire self-contained HTML document (up to 24 KiB UTF-8, inline CSS and optional JS, no remote assets or network). ",
                    "Use expected_revision 'new' to create or the current SHA-256 to replace. Keep html, body, and the outer wrapper transparent with no outer margin or padding: the tool card supplies the inset. ",
                    "Use spacing inside components. Let height follow content; avoid a fixed page height or 100vh. Inherit system typography and use --exec-label, --exec-secondary-label, --exec-separator and --exec-accent for theme colors. ",
                    "Optionally check the saved revision with inspect_html when available; use show_html to publish."
                ),
                schema(
                    json!({"name":name, "expected_revision":{"type":"string","pattern":"^(new|[0-9a-f]{64})$"}, "html":{"type":"string","minLength":1,"maxLength":MAX_HTML_BYTES}}),
                    &["name", "expected_revision", "html"],
                ),
            ),
            Mode::Read => (
                "read_html",
                "Read a private HTML draft's exact current source and SHA-256 revision. Does not publish or execute it.",
                schema(json!({"name":name}), &["name"]),
            ),
            Mode::Show => (
                "show_html",
                "Publish an immutable inline snapshot of the named draft at its exact current revision. Supply a short title, a plain-text fallback conveying the takeaway, and an initial height estimate in points. The inline and enlarged viewers then fit the content.",
                schema(
                    json!({"name":name,"revision":revision,"title":{"type":"string","minLength":1,"maxLength":160},"summary":{"type":"string","minLength":1,"maxLength":2048},"preferred_height":{"type":"integer","minimum":180,"maximum":520}}),
                    &["name", "revision", "title", "summary", "preferred_height"],
                ),
            ),
        };
        ToolDefinition {
            name: tool.into(),
            description: desc.into(),
            parameters,
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        let name = string(&args, "name", 255)?;
        if !valid_html_name(&name) {
            return Err(failure("Use a single safe .html basename."));
        }
        check_cancel(&context.cancel)?;
        let output = match self.0 {
            Mode::Write => {
                fields(&args, &["name", "expected_revision", "html"])?;
                let expected = string(&args, "expected_revision", 64)?;
                if context
                    .html_drafts
                    .current(&name)
                    .map_or("new", |d| &d.revision)
                    != expected
                {
                    return Err(stale());
                }
                let html = string(&args, "html", MAX_HTML_BYTES)?;
                if html.trim().is_empty() {
                    return Err(failure("html must be nonempty text."));
                }
                let id = new_id();
                let prepared = self
                    .1
                    .prepare(
                        context.conversation_id.clone(),
                        id.clone(),
                        name,
                        html.into_bytes(),
                    )
                    .await?;
                return Ok(Box::new(Write {
                    files: self.1.clone(),
                    prepared,
                    resource: ResourceRef {
                        id,
                        kind: ResourceKind::File,
                        call_id: context.call_id,
                    },
                    cancel: context.cancel,
                }));
            }
            Mode::Read => {
                fields(&args, &["name"])?;
                let snapshot = authorized_html_snapshot(&self.1, &context, &name, None).await?;
                ToolOutput {
                    text: format!("Revision: {}\n\n{}", snapshot.revision, snapshot.source),
                    details: None,
                }
            }
            Mode::Show => {
                fields(
                    &args,
                    &["name", "revision", "title", "summary", "preferred_height"],
                )?;
                integer(&args, "preferred_height", 180, 520, None)?;
                let title = string(&args, "title", 160)?;
                if title.trim().is_empty()
                    || title
                        .chars()
                        .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
                {
                    return Err(failure("title must be nonempty and single-line."));
                }
                let summary = string(&args, "summary", 2048)?;
                if summary.trim().is_empty() {
                    return Err(failure("summary must be nonempty text."));
                }
                let revision = string(&args, "revision", 64)?;
                let snapshot =
                    authorized_html_snapshot(&self.1, &context, &name, Some(&revision)).await?;
                ToolOutput {
                    text: summary,
                    details: Some(ToolDetails::Html {
                        version: 1,
                        name,
                        revision,
                        source: snapshot.source,
                    }),
                }
            }
        };
        Ok(Box::new(Action {
            approval: None,
            resources: vec![],
            details: output.details,
            execute: Box::new(move || {
                Box::pin(async move {
                    check_cancel(&context.cancel)?;
                    Ok(output.text)
                })
            }),
        }))
    }
}

struct Write {
    files: Arc<FileStore>,
    prepared: PreparedFile,
    resource: ResourceRef,
    cancel: tokio_util::sync::CancellationToken,
}
#[async_trait]
impl PreparedTool for Write {
    fn approval(&self) -> Option<&str> {
        None
    }
    fn resources(&self) -> Vec<ResourceRef> {
        vec![self.resource.clone()]
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        Ok(self.execute_output().await?.text)
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        check_cancel(&self.cancel)?;
        let file = self.files.put_prepared(self.prepared).await?;
        Ok(ToolOutput {
            text: format!(
                "Saved private draft {}. Revision: {}",
                file.name, file.sha256
            ),
            details: Some(ToolDetails::HtmlDraft {
                draft: HtmlDraftRef {
                    name: file.name,
                    revision: file.sha256,
                    file_id: file.id,
                },
            }),
        })
    }
}
