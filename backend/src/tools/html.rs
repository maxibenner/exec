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

// Shared by the author (who installs the listener) and the publisher (who declares its inputs).
const LIVE_SOURCE_HELP: &str = concat!(
    "For live HTML, declare up to 12 fixed, named sources at show_file. Authoring and publishing do not read them; inspect_file and remote clients stay offline. ",
    "The native macOS viewer automatically reads permitted sources only while the verified publication is in the viewport of the focused session and window and the app is active. Public HTTPS URLs require Fetch Content (fetch_content); safe workspace-relative files require workspace tools and Read File (read_file). Neither requires separate review or approval. ",
    "All code in the illustration, including remote libraries, can read delivered local data and display sensitive workspace contents without prompting. Declare only files suitable for that use. The page has no direct file, network or host access. ",
    "Viewing or reopening can contact the listed servers. Each request discloses the requested URL, client IP and timing. Never put secrets or private data in a URL: the server receives the path and query even when the model wrote them. ",
    "For a conversation PNG/JPEG (including user attachments), even without a workspace, declare {name:'photo',kind:'image',source:'asset:<UUID>',refresh:false} and use <img data-exec-source='photo'>, not src='asset:...'. ",
    "Set refresh:false for static text, images and all libraries: they load once per renderer. Use refresh:true only for text or images that actually change; the viewer reads them initially and about every 30 seconds while active, without a persistent stream. Listen with window.addEventListener('exec-source', ({detail:{name,kind,value}})=>{ /* update the view */ }); ",
    "For a live dashboard you may instead declare at most one stream: a fixed public HTTPS URL serving text/event-stream. Set refresh:false and omit sha256. Each complete SSE data message supplies a string on exec-source; never open an EventSource or socket in the page. EOF, limits or errors end that stream for this visibility period. ",
    "Text (plain text, CSV or JSON, up to 4 MiB) arrives as a UTF-8 string and images (PNG or JPEG, up to 64 MiB) as image data URLs. On failure the event has value:null. For images you can also use <img data-exec-source=\"name\">. ",
    "For a clickable inline preview of a local text source named notes, use <details><summary>Preview notes</summary><pre data-exec-source=\"notes\"></pre></details>. The text is displayed literally; collapsing the preview does not prevent the read. ",
    "For each script source, declare one browser-ready classic (UMD/IIFE) bundle, at most 4 MiB of nonblank UTF-8 without NUL. Use a workspace .js file or an exact public HTTPS URL serving text/javascript or application/javascript. Unpinned libraries can change even at versioned URLs. An optional trusted sha256 digest pins the exact bytes, not their safety; never fabricate a pin. ",
    "Listen on window for 'exec-library' with detail:{name,available}; it reports availability after insertion, not that the expected global exists. Verify that global before use. ",
    "When the publication becomes inactive the viewer cancels pending reads; it resumes automatically when active again. A failed source is not retried in the same visibility period. There are no host source buttons. Disable the corresponding permissions before viewing to block future reads; revocation cannot undo prior requests or disclosures. ",
    "Include a useful static fallback. preferred_height is an initial estimate; live HTML fits its content in the transcript up to 32,768 points. Growing the page does not expand its authorized read footprint. No raw fetch, imports, workers or writes; HTTPS reads use no redirects, proxies or credentials."
);

struct CreateIllustration(Arc<FileStore>);

pub fn create_illustration_tool(files: Arc<FileStore>) -> Arc<dyn Tool> {
    Arc::new(CreateIllustration(files))
}

#[async_trait]
impl Tool for CreateIllustration {
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: ILLUSTRATION_TOOL_NAME.into(),
            description: [concat!(
                "Save a private illustration draft in this conversation without displaying it. Supply the entire self-contained HTML document (up to 256 KiB UTF-8). Use expected_revision 'new' to create it or its exact current SHA-256 to replace it. Manual mode requires approval before saving. ",
                "Exec supplies its native macOS stylesheet when rendering; do not link, copy, or reset it. Unless the user explicitly requests a different style, follow the app's light and dark appearance. ",
                "Keep the page, outer wrapper, and drawing surface transparent. Use zero outer margin and padding (the viewer supplies the inset). Let content set the natural height; avoid a fixed page height or 100vh. ",
                "Use meaningful semantic elements such as headings, figures with captions, tables with headers, and labeled form controls. Inherit system fonts, including for drawing labels. ",
                "For grouped components use .exec-card, or tint their backgrounds with color-mix(in srgb, var(--exec-label) 4%, transparent). Use currentColor or var(--exec-label) for labels, var(--exec-secondary-label) for captions, and var(--exec-separator) for rules. ",
                "When the user hasn't specified colors, prefer var(--exec-accent) for interactive marks, selections, and primary emphasis, and var(--exec-series-1) through var(--exec-series-4) for multiple data series. Follow the user's requested palette or styling instead when specified. Use inline CSS and optional inline JavaScript. The page has no direct file or network access; use named live sources for external data or images. ",
                "If inspect_file is enabled, you may inspect the saved revision privately. Use show_file separately with that exact revision to publish."
            ), LIVE_SOURCE_HELP].join(" "),
            parameters: schema(
                json!({
                    "path":{"type":"string","maxLength":255,"pattern":"^[A-Za-z0-9][A-Za-z0-9._-]*\\.html$","description":"A single safe ASCII .html basename, never a workspace path or URL."},
                    "expected_revision":{"type":"string","pattern":"^(new|[0-9a-f]{64})$"},
                    "html":{"type":"string","minLength":1,"maxLength":MAX_HTML_BYTES,"description":"The complete nonblank document, at most 256 KiB of UTF-8."}
                }),
                &["path", "expected_revision", "html"],
            ),
        }
    }

    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(&args, &["path", "expected_revision", "html"])?;
        check_cancel(&context.cancel)?;
        let path = string(&args, "path", 255)?;
        if !valid_html_name(&path) {
            return Err(failure("Use a single safe .html basename."));
        }
        let expected = string(&args, "expected_revision", 64)?;
        let current = context.session_files.current(&path);
        if current.map_or("new", |file| file.revision.as_str()) != expected {
            return Err(failure(
                "Session file revision mismatch. Use 'new' to create a draft or read_file with scope 'session' for the current revision.",
            ));
        }
        let html = string(&args, "html", MAX_HTML_BYTES)?;
        if html.trim().is_empty() {
            return Err(failure("html must be a nonblank document."));
        }
        let (verb, before) = match current {
            Some(file) => ("Replace", files::load_session_source(&self.0, file).await?),
            None => ("Create", String::new()),
        };
        let approval = format!(
            "{verb} private illustration \"{path}\"\nRevision: {expected}\nWhole document:\n{html}"
        );
        let proposal = files::Proposal::new(format!("session:{path}"), &before, html, approval);
        files::prepare_session_write(&self.0, context, path, proposal).await
    }
}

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
        let sources = json!({
            "type":"array", "maxItems":12,
            "description":"Optional for .html only. Omitted, null or [] means no live sources.",
            "items":schema(json!({
                "name":{"type":"string","pattern":"^[A-Za-z][A-Za-z0-9_-]{0,31}$","description":"Unique source name within this publication."},
                "kind":{"type":"string","enum":["text","image","script","stream"],"description":"At most one stream per publication; it requires a public HTTPS text/event-stream endpoint. For script, provide one browser-ready classic (UMD/IIFE) bundle; workspace scripts require a .js suffix."},
                "source":{"type":"string","minLength":1,"maxLength":2048,"description":"At most 2048 UTF-8 bytes. For static images, asset:<UUID> from this conversation. Otherwise public https:// URL without credentials or fragment, or workspace-relative file using ASCII letters, digits, dots, underscores or hyphens; no hidden components, symlinks, trailing dots or device names."},
                "refresh":{"type":"boolean","default":false,"description":"Use false for static text, images, scripts and streams; true only for live text or images that need periodic reads."},
                "sha256":{"type":"string","pattern":"^[0-9a-f]{64}$","description":"Optional for script only: trusted SHA-256 of the exact source bytes. Omit or use null if unknown or not a script; never fabricate a pin."}
            }), &["name", "kind", "source", "refresh"])
        });
        ToolDefinition {
            name: "show_file".into(),
            description: [concat!(
                "Publish an immutable inline snapshot of a nonblank session document at its exact current revision, or display an existing managed PNG or JPEG without creating a copy. ",
                "Supply a short title, a plain-text takeaway to record with the publication, and optionally an initial height in points (default 320)."
            ), LIVE_SOURCE_HELP].join(" "),
            parameters: schema(
                json!({"path":path,"revision":revision,"title":{"type":"string","minLength":1,"maxLength":160},"summary":{"type":"string","minLength":1,"maxLength":2048},"preferred_height":{"type":"integer","minimum":180,"maximum":520,"default":320},"sources":sources}),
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
            &[
                "path",
                "revision",
                "title",
                "summary",
                "preferred_height",
                "sources",
            ],
        )?;
        for source in parse_illustration_sources("show_file", &args)? {
            if let Some(id) = source.source.strip_prefix("asset:") {
                if self.images.is_none() {
                    return Err(failure("Image store unavailable."));
                }
                if !context.available_images.iter().any(|image| image.id == id) {
                    return Err(failure("Image is not available in this conversation."));
                }
            }
        }
        if let Some(items) = args.get("sources").and_then(|v| v.as_array())
            && items
                .iter()
                .any(|s| s.get("refresh").and_then(|v| v.as_bool()).is_none())
        {
            return Err(failure(
                "Set refresh to false for an asset or stream, or true for periodically changing text or images.",
            ));
        }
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
    async fn illustration_provides_the_authoring_contract_without_prescribing_a_drawing_format() {
        let temp = tempfile::tempdir().unwrap();
        let files = FileStore::open(temp.path().join("files")).await.unwrap();
        let publisher = create_html_tools(files.clone()).pop().unwrap().definition();
        for authoring_hint in [
            "stylesheet",
            "--exec-",
            ".exec-card",
            "transparent",
            "inline CSS",
        ] {
            assert!(!publisher.description.contains(authoring_hint));
        }
        let tool = create_illustration_tool(files);
        assert!(!tool.supports_workspace());
        let def = tool.definition();
        assert_eq!(def.name, "create_illustration");
        assert!(def.parameters["properties"].get("sources").is_none());
        for description in [&def.description, &publisher.description] {
            for hint in [
                "up to 12 fixed, named sources at show_file",
                "in the viewport of the focused session and window and the app is active",
                "resumes automatically",
                "HTTPS URLs require Fetch Content (fetch_content)",
                "workspace-relative files require workspace tools and Read File (read_file)",
                "Neither requires separate review or approval",
                "inspect_file and remote clients stay offline",
                "All code in the illustration, including remote libraries, can read delivered local data",
                "display sensitive workspace contents without prompting",
                "no direct file, network or host access",
                "requested URL, client IP and timing",
                "server receives the path and query even when the model wrote them",
                "refresh:false",
                "at most one stream",
                "text/event-stream",
                "never open an EventSource",
                "EOF, limits or errors",
                "optional trusted sha256 digest pins the exact bytes, not their safety",
                "not retried in the same visibility period",
                "exec-source",
                "<img data-exec-source=\"name\">",
                "UMD/IIFE",
                "exec-library",
                "detail:{name,available}",
                "never fabricate a pin",
                "30 seconds",
                "value:null",
                "fallback",
                "inspect_file",
            ] {
                assert!(description.contains(hint), "missing {hint}");
            }
        }
        let manifest = &publisher.parameters["properties"]["sources"];
        assert_eq!(
            publisher.parameters["required"],
            json!(["path", "revision", "title", "summary"])
        );
        assert_eq!(manifest["type"], "array");
        assert_eq!(manifest["maxItems"], 12);
        assert_eq!(manifest["items"]["additionalProperties"], false);
        assert_eq!(
            manifest["items"]["required"],
            json!(["name", "kind", "source", "refresh"])
        );
        assert_eq!(
            manifest["items"]["properties"]["refresh"]["type"],
            "boolean"
        );
        assert_eq!(
            manifest["items"]["properties"]["kind"]["enum"],
            json!(["text", "image", "script", "stream"])
        );
        assert_eq!(
            manifest["items"]["properties"]["sha256"]["pattern"],
            "^[0-9a-f]{64}$"
        );
        assert_eq!(
            def.parameters["required"],
            json!(["path", "expected_revision", "html"])
        );
        assert_eq!(def.parameters["additionalProperties"], false);
        assert_eq!(
            def.parameters["properties"]["html"]["maxLength"],
            MAX_HTML_BYTES
        );
        for term in [
            "stylesheet",
            "transparent",
            "drawing surface",
            ".exec-card",
            "currentColor",
            "--exec-series-1",
            "inspect_file",
            "show_file",
        ] {
            assert!(def.description.contains(term), "missing {term}");
        }
        let guidance = def.description.to_lowercase();
        for format in ["svg", "canvas"] {
            assert!(!guidance.contains(format));
        }
    }

    #[tokio::test]
    async fn illustration_only_stores_a_validated_private_document_after_approval() {
        let temp = tempfile::tempdir().unwrap();
        let files = FileStore::open(temp.path().join("files")).await.unwrap();
        let tool = create_illustration_tool(files.clone());
        let path = "plot.v2-dark_1.html";
        let workspace_file = temp.path().join(path);
        std::fs::write(&workspace_file, "workspace original").unwrap();
        let mut context = ToolContext::idle(
            new_id(),
            "fake".into(),
            None,
            temp.path().to_str().unwrap().into(),
            None,
        );
        context.call_id = "author".into();
        let prepare = |args: serde_json::Value| {
            tool.prepare(args.as_object().unwrap().clone(), context.clone())
        };
        let args =
            |path: &str, html: &str| json!({"path":path,"expected_revision":"new","html":html});
        let mut html = "<!doctype html><title>Café</title><p>Unchanged bytes</p>".to_owned();
        html.push_str(&" ".repeat(MAX_HTML_BYTES - html.len()));
        for name in [
            "../plot.html",
            "a/b.html",
            "https://example.org/a.html",
            "plot.svg",
            "plot.HTML",
            ".html",
        ] {
            assert!(prepare(args(name, "<p>X</p>")).await.is_err(), "{name}");
        }
        for invalid in ["", " \t\n", "x\0y", &format!("{html}x")] {
            assert!(prepare(args(path, invalid)).await.is_err());
        }
        let mut extra = args(path, &html);
        extra["scope"] = json!("workspace");
        assert!(prepare(extra).await.is_err());
        let mut stale = args(path, &html);
        stale["expected_revision"] = json!("a".repeat(64));
        assert!(prepare(stale).await.is_err());

        let action = prepare(args(path, &html)).await.unwrap();
        assert!(action.approval().unwrap().contains(path));
        assert!(
            matches!(action.details(), Some(ToolDetails::Edit { path: label, .. }) if label == format!("session:{path}"))
        );
        let resources = action.resources();
        let [resource] = resources.as_slice() else {
            panic!("expected one reservation")
        };
        assert_eq!(resource.kind, ResourceKind::File);
        assert_eq!(resource.call_id, context.call_id);
        assert!(files.resolve(vec![resource.id.clone()]).await.is_err());
        let result = action.execute_output().await.unwrap();
        let Some(ToolDetails::SessionFile { file }) = result.details else {
            panic!("expected a private file reference")
        };
        assert_eq!(file.name, path);
        assert_eq!(file.file_id, resource.id);
        assert_eq!(file.revision, revision(html.as_bytes()));
        assert!(
            result.text.contains(&file.revision)
                && !result.text.contains(&file.file_id)
                && !result.text.contains("<p>")
        );
        assert_eq!(files.load_session_file(file).await.unwrap(), html);
        assert_eq!(
            std::fs::read_to_string(workspace_file).unwrap(),
            "workspace original"
        );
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
        let mut with_sources = args.clone();
        with_sources.insert(
            "sources".into(),
            json!([{"name":"photo","kind":"image","source":"photo.png"}]),
        );
        assert!(tool.prepare(with_sources, context.clone()).await.is_err());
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
