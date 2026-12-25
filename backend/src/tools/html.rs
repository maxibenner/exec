//! Publication records only a live target. No page bytes or server credentials
//! are put in the transcript. Inspection resolves the exact same targets.
use super::*;
use crate::{check_cancel, service::site::LocalSite};
use serde_json::json;
use std::path::PathBuf;

pub(super) enum Target {
    Local(LocalSite),
    Online(String),
}

fn definition(inspection: bool) -> ToolDefinition {
    let mut description = String::from(
        "show: Open a live file or URL inline. Reopening loads current content, not a snapshot. Scripts, relative URLs and network requests work.",
    );
    let mut properties = json!({
        "mode":{"type":"string","enum":["show"]},
        "path":{"type":"string","minLength":1,"description":"Local file, directory with index.html, or http(s) URL."},
        "root":{"type":"string","minLength":1,"description":"Local site directory, default: file's parent. Scripts can read this whole directory and send its contents over the network. Use a dedicated folder."},
        "preferred_height":{"type":"integer","minimum":1,"description":"Show only. Initial viewport height in points."}
    });
    if inspection {
        description.push_str(" inspect: Sample privately in WebKit without publishing. This also runs scripts and may contact servers. Returns untrusted text, layout, sampled local HTTP failures, error counts and viewport pixels for the next vision response only. Never substitute screen capture.");
        properties["mode"]["enum"] = json!(["show", "inspect"]);
        properties["width"] = json!({"type":"integer","minimum":240,"maximum":1440,"default":640,"description":"Inspect only. Viewport width in CSS pixels."});
        properties["height"] = json!({"type":"integer","minimum":180,"maximum":2160,"default":360,"description":"Inspect only. Viewport height in CSS pixels."});
    }
    ToolDefinition {
        name: "show_file".into(),
        description,
        parameters: schema(properties, &["mode", "path"]),
    }
}

pub(super) async fn resolve(
    args: &Arguments,
    context: &ToolContext,
    workspace: bool,
) -> Result<Target> {
    check_cancel(&context.cancel)?;
    let text = |name: &str| {
        args.get(name)
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty() && !s.contains('\0'))
            .map(str::to_owned)
            .ok_or_else(|| {
                failure(format!(
                    "{name} must be a nonempty string without NUL bytes."
                ))
            })
    };
    let path = text("path")?;
    let root = args
        .get("root")
        .filter(|v| !v.is_null())
        .map(|_| text("root"))
        .transpose()?;
    if path.contains("://") {
        let invalid = || failure("Use a valid HTTP or HTTPS URL without embedded credentials.");
        let url = reqwest::Url::parse(&path).map_err(|_| invalid())?;
        if !matches!(url.scheme(), "http" | "https")
            || !url.has_host()
            || !url.username().is_empty()
            || url.password().is_some()
            || path.contains('\\')
            || path.chars().any(char::is_control)
        {
            return Err(invalid());
        }
        if root.is_some() {
            return Err(failure("root is only for local sites."));
        }
        return Ok(Target::Online(url.into()));
    }
    let mut context = context.clone();
    if !workspace {
        context.workspace.clear();
        context.shell_enabled = false;
    }
    blocking(move || {
        check_cancel(&context.cancel)?;
        let mut entry = context.resolve_path(&path, false)?;
        if entry.is_dir() {
            entry.push("index.html");
        }
        let parent = entry
            .parent()
            .ok_or_else(|| failure("Expected a site entry file."))?;
        let mut directory = match root {
            Some(root) => context.resolve_path(&root, false)?,
            None => parent.to_owned(),
        };
        // Shell paths may use OS aliases (e.g. /tmp on macOS) and '..'. Store
        // the resolved location, never re-resolve aliases on a later read.
        if context.shell_enabled {
            let canonical = |p: &std::path::Path| -> Result<PathBuf> {
                p.canonicalize()
                    .map_err(|e| failure(format!("Resolve {}: {e}", p.display())))
            };
            directory = canonical(&directory)?;
            let name = entry
                .file_name()
                .ok_or_else(|| failure("Expected a site entry file."))?;
            entry = canonical(parent)?.join(name);
        }
        let site = LocalSite::new(directory, entry).map_err(|e| failure(e.to_string()))?;
        site.check_entry()
            .map_err(|e| failure(format!("Open {path}: {e}")))?;
        check_cancel(&context.cancel)?;
        Ok(Target::Local(site))
    })
    .await
}

struct ShowFile {
    workspace: bool,
}

pub fn create_show_file_tool(workspace: bool) -> Arc<dyn Tool> {
    Arc::new(ShowFile { workspace })
}

#[async_trait]
impl Tool for ShowFile {
    fn definition(&self) -> ToolDefinition {
        definition(true)
    }

    fn contextual_definition(&self, _: &ToolContext) -> Option<ToolDefinition> {
        (!inspect_html::available()).then(|| definition(false))
    }

    async fn prepare(
        &self,
        mut args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        // Strict providers send null for unused options. Older publications omit mode.
        let mode = args.remove("mode").unwrap_or_else(|| json!("show"));
        args.retain(|key, value| {
            !value.is_null() || !matches!(key.as_str(), "preferred_height" | "width" | "height")
        });
        match mode.as_str() {
            Some("inspect") => return inspect_html::prepare(args, context, self.workspace).await,
            Some("show") => {}
            _ => return Err(failure("mode must be show or inspect.")),
        }
        fields(&args, &["path", "root", "preferred_height"])?;
        let preferred_height = args
            .get("preferred_height")
            .map(|_| {
                integer(&args, "preferred_height", 1, u32::MAX.into(), None)
                    .map(|height| height as u32)
            })
            .transpose()?;
        let (path, root) = match resolve(&args, &context, self.workspace).await? {
            Target::Online(url) => (url, None),
            Target::Local(site) => (
                context.portable_path(&site.path()),
                Some(context.portable_path(site.root())),
            ),
        };
        Ok(Box::new(Action {
            resources: vec![],
            approval: None,
            details: Some(ToolDetails::Site {
                path,
                root,
                preferred_height,
            }),
            execute: Box::new(move || {
                Box::pin(async move {
                    check_cancel(&context.cancel)?;
                    Ok("Published live site.".into())
                })
            }),
        }))
    }
}
