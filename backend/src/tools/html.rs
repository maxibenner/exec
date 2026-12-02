use super::*;
use crate::{check_cancel, files::FileStore, images::ImageStore};
use serde_json::json;

/// A verified immutable text snapshot, with no host path or internal asset ID.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HtmlSnapshot {
    pub name: String,
    pub revision: String,
    pub source: String,
}

pub(super) enum ResolvedFile {
    Html(HtmlSnapshot),
    Svg(HtmlSnapshot),
    Image(ImageRef),
}

/// Select only from consumed, currently owned sources. Images are references: the
/// caller must use ImageStore::load to check the payload against this metadata.
pub(super) async fn resolve_file(
    files: &FileStore,
    context: &ToolContext,
    path: &str,
    revision: &str,
) -> Result<ResolvedFile> {
    check_cancel(&context.cancel)?;
    if !valid_session_file_revision(revision) {
        return Err(failure(
            "revision must be the exact lowercase SHA-256 digest.",
        ));
    }
    if let Some(id) = path.strip_prefix("asset:") {
        if !valid_id(id) {
            return Err(failure("Use asset:<UUID> for a managed PNG or JPEG."));
        }
        let image = context
            .available_images
            .iter()
            .find(|image| image.id == id)
            .ok_or_else(|| failure("Image is not available in this conversation."))?;
        image.validate()?;
        if image.sha256 != revision {
            return Err(failure(
                "Image revision mismatch. Use the sha256 from its metadata.",
            ));
        }
        return Ok(ResolvedFile::Image(image.clone()));
    }
    if !valid_session_file_name(path) || !(path.ends_with(".html") || path.ends_with(".svg")) {
        return Err(failure(
            "Use a single safe .html or .svg session basename, or asset:<UUID>.",
        ));
    }
    let snapshot = session_snapshot(files, context, path, Some(revision)).await?;
    Ok(if path.ends_with(".svg") {
        ResolvedFile::Svg(snapshot)
    } else {
        ResolvedFile::Html(snapshot)
    })
}

async fn session_snapshot(
    files: &FileStore,
    context: &ToolContext,
    name: &str,
    revision: Option<&str>,
) -> Result<HtmlSnapshot> {
    let file = context
        .session_files
        .current(name)
        .ok_or_else(|| failure("No session file with that name in this conversation."))?;
    if revision.is_some_and(|r| r != file.revision) {
        return Err(failure(
            "Session file revision mismatch. Use read_file with scope 'session' to get the current revision.",
        ));
    }
    let source = files::load_session_source(files, file).await?;
    check_cancel(&context.cancel)?;
    if source.trim().is_empty() {
        return Err(failure("Cannot display a blank session file."));
    }
    Ok(HtmlSnapshot {
        name: file.name.clone(),
        revision: file.revision.clone(),
        source,
    })
}

/// Compatibility API for custom Rust callers. This does not register a tool.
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
    session_snapshot(files, context, name, revision).await
}

pub(super) const SESSION_HTML_GUIDANCE: &str = concat!(
    "For session .html authored for show_file, the viewer automatically applies its stylesheet. ",
    "Do not link or copy it or add a CSS reset. Prefer semantic HTML: headings, tables with captions, and native form controls. ",
    "Use .exec-card for optional grouping. Keep html, body, and the outer wrapper transparent with zero outer margin and padding; let content set the height. ",
    "Add inline CSS only if needed for layout; inline JS is optional. Theme colors: --exec-label, --exec-secondary-label, --exec-separator, --exec-accent; ",
    "chart palette: --exec-series-1, --exec-series-2, --exec-series-3, --exec-series-4. SVG embedded in this HTML can inherit currentColor and use the palette. ",
    "Optionally check the saved revision with inspect_file before publishing."
);

struct ShowFile {
    files: Arc<FileStore>,
    images: Option<Arc<ImageStore>>,
}

pub fn create_show_file_tool(files: Arc<FileStore>, images: Arc<ImageStore>) -> Arc<dyn Tool> {
    Arc::new(ShowFile {
        files,
        images: Some(images),
    })
}

/// Compatibility constructor for custom catalogs without an image store.
pub fn create_html_tools(files: Arc<FileStore>) -> Vec<Arc<dyn Tool>> {
    vec![Arc::new(ShowFile {
        files,
        images: None,
    })]
}

#[async_trait]
impl Tool for ShowFile {
    fn definition(&self) -> ToolDefinition {
        let path = json!({"type":"string","description":"A .html or .svg session basename, or asset:<UUID> for an available conversation PNG or JPEG. Never a workspace or host path.","maxLength":255});
        let revision = json!({"type":"string","pattern":"^[0-9a-f]{64}$","description":"Exact current session file revision, or the image metadata's sha256."});
        ToolDefinition {
            name: "show_file".into(),
            description: concat!(
                "Display an immutable inline snapshot of a nonblank .html or .svg session file created with edit_file, or show an existing managed PNG or JPEG without creating a copy. ",
                "For session .html, the viewer automatically applies its stylesheet. ",
                "Supply a short title, a plain-text fallback conveying the takeaway, and optionally an initial height in points (default 320)."
            ).into(),
            parameters: schema(
                json!({"path":path,"revision":revision,"title":{"type":"string","minLength":1,"maxLength":160},"summary":{"type":"string","minLength":1,"maxLength":2048},"preferred_height":{"type":"integer","minimum":180,"maximum":520,"default":320}}),
                &["path", "revision", "title", "summary"],
            ),
        }
    }
    async fn prepare(
        &self,
        mut args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(
            &args,
            &["path", "revision", "title", "summary", "preferred_height"],
        )?;
        // Strict providers encode omitted optional fields as null.
        if args
            .get("preferred_height")
            .is_some_and(serde_json::Value::is_null)
        {
            args.remove("preferred_height");
        }
        integer(&args, "preferred_height", 180, 520, Some(320))?;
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
        let path = string(&args, "path", 255)?;
        let revision = string(&args, "revision", 64)?;
        let details = match resolve_file(&self.files, &context, &path, &revision).await? {
            ResolvedFile::Html(s) => ToolDetails::Html {
                version: 1,
                name: s.name,
                revision: s.revision,
                source: s.source,
            },
            ResolvedFile::Svg(s) => ToolDetails::Svg {
                version: 1,
                name: s.name,
                revision: s.revision,
                source: s.source,
            },
            ResolvedFile::Image(image) => {
                self.images
                    .as_ref()
                    .ok_or_else(|| failure("Image store unavailable."))?
                    .load(&image)
                    .await
                    .map_err(|_| failure("Image is unreadable or failed integrity checks."))?;
                check_cancel(&context.cancel)?;
                ToolDetails::ShownImage { image }
            }
        };
        Ok(Box::new(Action {
            approval: None,
            resources: vec![],
            details: Some(details),
            execute: Box::new(move || {
                Box::pin(async move {
                    check_cancel(&context.cancel)?;
                    Ok(summary)
                })
            }),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn html_authoring_guidance_is_scoped_to_session_edits_for_show_file() {
        let temp = tempfile::tempdir().unwrap();
        let files = FileStore::open(temp.path().join("files")).await.unwrap();
        let edit_description = |tools: Vec<Arc<dyn Tool>>| {
            tools
                .into_iter()
                .map(|t| t.definition())
                .find(|d| d.name == "edit_file")
                .unwrap()
                .description
        };
        let workspace = edit_description(create_file_tools());
        let images = ImageStore::open(temp.path().join("images")).await.unwrap();
        let publisher = create_show_file_tool(files.clone(), images)
            .definition()
            .description;
        assert!(!workspace.contains("stylesheet") && !workspace.contains("show_file"));
        assert!(
            publisher
                .contains("For session .html, the viewer automatically applies its stylesheet")
        );

        for workspace_enabled in [false, true] {
            let edit = edit_description(create_persistent_file_tools(
                workspace_enabled,
                files.clone(),
            ));
            let (general, html) = edit
                .split_once("For session .html authored for show_file")
                .unwrap();
            assert!(general.contains("standalone .svg renders as an isolated image"));
            assert!(html.contains("automatically applies its stylesheet"));
            assert!(html.contains(".exec-card") && html.contains("--exec-accent"));
        }
    }

    #[tokio::test]
    async fn show_checks_the_consumed_reference_against_the_stored_pixels() {
        let temp = tempfile::tempdir().unwrap();
        let files = FileStore::open(temp.path().join("files")).await.unwrap();
        let root = temp.path().join("images");
        let images = ImageStore::open(root.clone()).await.unwrap();
        let png = |value| {
            let mut out = std::io::Cursor::new(Vec::new());
            image::RgbImage::from_pixel(1, 1, image::Rgb([value, 0u8, 0u8]))
                .write_to(&mut out, image::ImageFormat::Png)
                .unwrap();
            out.into_inner()
        };
        let image = images
            .put(new_id(), "example.png".into(), png(1))
            .await
            .unwrap();
        let mut context = ToolContext::idle(new_id(), "fake".into(), None, String::new(), None);
        context.available_images.push(image.clone());
        let tool = create_show_file_tool(files, images);
        let args = json!({"path": format!("asset:{}", image.id), "revision": image.sha256,
            "title": "Example", "summary":"One pixel", "preferred_height":null})
        .as_object()
        .unwrap()
        .clone();
        let action = tool.prepare(args.clone(), context.clone()).await.unwrap();
        assert!(action.resources().is_empty());
        let result = action.execute_output().await.unwrap();
        assert_eq!(result.text, "One pixel");
        assert!(
            matches!(result.details, Some(ToolDetails::ShownImage { image: shown }) if shown == image)
        );

        // The replacement is a valid PNG of the same dimensions, but is not the selected version.
        std::fs::write(root.join(format!("{}.image", image.id)), png(2)).unwrap();
        assert!(tool.prepare(args, context).await.is_err());
    }
}
