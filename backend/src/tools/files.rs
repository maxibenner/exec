use super::edit_diff::edit_diff;
use super::{workspace::*, *};
use crate::{
    check_cancel,
    files::{FileStore, PreparedFile},
    storage::{same_file, unchanged},
};
use serde_json::json;
use std::{
    fs::{self, OpenOptions, Permissions},
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::Path,
    sync::Mutex,
    time::{Duration, Instant},
};
static WRITES: Mutex<()> = Mutex::new(());
#[derive(Clone, Copy)]
enum Kind {
    List,
    Read,
    Search,
    Edit,
}
struct FileTool {
    kind: Kind,
    workspace_enabled: bool,
    session: Option<Arc<FileStore>>,
}
pub fn create_file_tools() -> Vec<Arc<dyn Tool>> {
    file_tools(true, None)
}
pub(crate) fn create_persistent_file_tools(
    workspace_enabled: bool,
    files: Arc<FileStore>,
) -> Vec<Arc<dyn Tool>> {
    file_tools(workspace_enabled, Some(files))
}
fn file_tools(workspace_enabled: bool, session: Option<Arc<FileStore>>) -> Vec<Arc<dyn Tool>> {
    [Kind::List, Kind::Read, Kind::Search, Kind::Edit]
        .into_iter()
        .filter(|kind| workspace_enabled || matches!(kind, Kind::Read | Kind::Edit))
        .map(|kind| {
            Arc::new(FileTool {
                kind,
                workspace_enabled,
                session: session.clone(),
            }) as Arc<dyn Tool>
        })
        .collect()
}
#[async_trait]
impl Tool for FileTool {
    fn supports_workspace(&self) -> bool {
        self.workspace_enabled
    }
    fn session_only_definition(&self) -> Option<ToolDefinition> {
        if !matches!(self.kind, Kind::Read | Kind::Edit) {
            return None;
        }
        Some(
            Self {
                kind: self.kind,
                workspace_enabled: false,
                session: Some(self.session.clone()?),
            }
            .definition(),
        )
    }
    fn definition(&self) -> ToolDefinition {
        let (name, description, mut properties, required) = match self.kind {
            Kind::List => (
                "list_files",
                "List one workspace directory. Use a workspace-relative path with forward slashes, never an absolute path, '..', or backslashes. Use '.' for the workspace root. Symlinks are not followed. Output is bounded.",
                json!({"path":{"type":"string"}}),
                vec!["path"],
            ),
            Kind::Read => (
                "read_file",
                "Read 1–400 lines of a UTF-8 file with its full-file revision. Output is bounded to 32 KiB.",
                json!({"path":{"type":"string"},"start_line":{"type":"integer","minimum":1},"end_line":{"type":"integer","minimum":1}}),
                vec!["path", "start_line", "end_line"],
            ),
            Kind::Search => (
                "search_text",
                "Bounded case-sensitive literal search within a directory. The path must name a directory, not a file. Use a workspace-relative path with forward slashes, never an absolute path, '..', or backslashes. Use '.' for the workspace root. Skips hidden entries, node_modules, dist, symlinks, binary and oversized files; reports incomplete searches.",
                json!({"path":{"type":"string"},"query":{"type":"string","minLength":1}}),
                vec!["path", "query"],
            ),
            Kind::Edit => (
                "edit_file",
                "Propose one unique exact replacement, requiring approval in Manual mode. Read first and supply its revision. For creation, use expected_revision 'new' and empty old_text.",
                json!({"path":{"type":"string"},"expected_revision":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"}}),
                vec!["path", "expected_revision", "old_text", "new_text"],
            ),
        };
        let mut description = description.to_owned();
        if matches!(self.kind, Kind::Read | Kind::Edit) {
            // Optional in the base schema; strict providers require it and allow null.
            let scopes = match (self.workspace_enabled, self.session.is_some()) {
                (true, true) => vec!["workspace", "session"],
                (true, false) => vec!["workspace"],
                _ => vec!["session"],
            };
            properties["scope"] = json!({"type":"string", "enum": scopes, "description":"Omission or null means workspace."});
            if self.workspace_enabled {
                description.push_str(if matches!(self.kind, Kind::Read) {
                    " Workspace paths are relative to the selected workspace (regular files up to 64 MiB)."
                } else {
                    " Workspace paths are relative to the selected workspace (max 1 MiB, existing parent)."
                });
            } else {
                description.push_str(" Workspace access is off; set scope to 'session'.");
            }
            if self.session.is_some() {
                description.push_str(" For scope 'session', path is a private conversation file (max 256 KiB): one ASCII basename starting with a letter or digit, using only letters, digits, dot, underscore and hyphen.");
            }
        }
        ToolDefinition {
            name: name.into(),
            description,
            parameters: schema(properties, &required),
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        let kind = self.kind;
        let allowed: &[&str] = match kind {
            Kind::List => &["path"],
            Kind::Read => &["path", "start_line", "end_line", "scope"],
            Kind::Search => &["path", "query"],
            Kind::Edit => &["path", "expected_revision", "old_text", "new_text", "scope"],
        };
        fields(&args, allowed)?;
        match args.get("scope") {
            None | Some(serde_json::Value::Null) => (),
            Some(v) if v == "workspace" => (),
            Some(v) if v == "session" => {
                let files = self
                    .session
                    .as_ref()
                    .ok_or_else(|| failure("Session file access is unavailable."))?;
                return prepare_session(kind, &args, context, files).await;
            }
            _ => return Err(failure("scope must be 'workspace', 'session', or null.")),
        }
        if !self.workspace_enabled || context.workspace.is_empty() {
            return Err(failure(
                "Workspace file access is disabled. Use scope 'session' for private conversation files.",
            ));
        }
        blocking(move || {
            let path = relative_path(&string(&args, "path", 4096)?)?;
            let workspace = Workspace::new(&context.workspace, context.cancel)?;
            if matches!(kind, Kind::Edit) {
                return prepare_edit(args, path, workspace);
            }
            let (start, end) = if matches!(kind, Kind::Read) {
                line_range(&args)?
            } else {
                (0, 0)
            };
            let query = if matches!(kind, Kind::Search) {
                let q = string(&args, "query", 4096)?;
                if q.is_empty() || q.contains(['\r', '\n']) {
                    return Err(failure("Search requires a nonempty single-line literal."));
                }
                q
            } else {
                String::new()
            };
            Ok(Box::new(Action {
                resources: vec![],
                details: None,
                approval: None,
                execute: Box::new(move || {
                    Box::pin(blocking(move || match kind {
                        Kind::List => list(&workspace, &path),
                        Kind::Read => read_workspace_lines(&workspace, &path, start, end),
                        Kind::Search => search(&workspace, &path, &query),
                        Kind::Edit => unreachable!(),
                    }))
                }),
            }) as Box<dyn PreparedTool>)
        })
        .await
    }
}
fn quoted(s: &str) -> String {
    serde_json::to_string(s).unwrap()
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum Scope {
    Workspace,
    Session,
}
pub(super) struct Proposal {
    data: Vec<u8>,
    details: ToolDetails,
    approval: String,
}
impl Proposal {
    pub(super) fn new(label: String, before: &str, after: String, approval: String) -> Self {
        let (diff, truncated) = edit_diff(&label, before, &after);
        Self {
            data: after.into_bytes(),
            details: ToolDetails::Edit {
                path: label,
                diff,
                truncated,
            },
            approval,
        }
    }
}
/// Both scopes use the same revision precondition, unique replacement and approval preview.
fn propose(args: &Arguments, path: &str, before: Option<&str>, scope: Scope) -> Result<Proposal> {
    let expected = string(args, "expected_revision", 64)?;
    let limit = match scope {
        Scope::Workspace => 32768,
        Scope::Session => MAX_SESSION_FILE_BYTES,
    };
    let old = string(args, "old_text", limit)?;
    let new = string(args, "new_text", limit)?;
    if let Some(before) = before {
        if expected != revision(before.as_bytes()) {
            return Err(failure(
                "Revision mismatch. Read the file again before proposing an edit. Nothing was written.",
            ));
        }
    } else if expected != "new" || !old.is_empty() {
        return Err(failure(
            "Creation requires expected_revision 'new' and empty old_text.",
        ));
    }
    let original = before.unwrap_or_default();
    let after = if old.is_empty() {
        if !original.is_empty() {
            return Err(failure(
                "old_text must match one nonempty block in an existing file.",
            ));
        }
        new.clone()
    } else {
        let Some(index) = original.find(&old) else {
            return Err(failure(
                "old_text must match exactly once, including overlapping matches.",
            ));
        };
        // Include overlapping matches, without scanning large byte windows one by one.
        let next = original.ceil_char_boundary(index + 1);
        if original[next..].contains(&old) {
            return Err(failure(
                "old_text must match exactly once, including overlapping matches.",
            ));
        }
        format!(
            "{}{}{}",
            &original[..index],
            new,
            &original[index + old.len()..]
        )
    };
    if before == Some(after.as_str()) {
        return Err(failure("Edit is unchanged."));
    }
    let label = match scope {
        Scope::Workspace => {
            if after.len() > FILE_LIMIT {
                return Err(failure("Edit exceeds 1 MiB."));
            }
            path.to_owned()
        }
        Scope::Session => {
            if after.len() > MAX_SESSION_FILE_BYTES {
                return Err(failure("Session file exceeds 256 KiB."));
            }
            if valid_html_name(path) && after.trim().is_empty() {
                return Err(failure("An HTML session file must not be blank."));
            }
            format!("session:{path}")
        }
    };
    let approval = format!(
        "{}{} {}\nRevision: {expected}\nReplace exact text:\n{}\nWith:\n{}{}",
        if before.is_some() { "Edit" } else { "Create" },
        if scope == Scope::Session {
            " session file"
        } else {
            ""
        },
        quoted(path),
        quoted(&old),
        quoted(&new),
        if before.is_some() && scope == Scope::Workspace {
            "\nMetadata: preserves POSIX owner/group/mode only; ACLs and extended attributes are not retained."
        } else {
            ""
        }
    );
    // Session review is bounded by the two byte-limited, JSON-quoted fields above.
    if scope == Scope::Workspace && approval.len() > 65536 {
        return Err(failure("Approval exceeds 64 KiB. Propose a smaller edit."));
    }
    Ok(Proposal::new(label, original, after, approval))
}
fn prepare_edit(
    args: Arguments,
    path: String,
    workspace: Workspace,
) -> Result<Box<dyn PreparedTool>> {
    if path == "." {
        return Err(failure("Choose a file, not the workspace root."));
    }
    let (_, initial) = workspace.path(&path, true)?;
    let before = if initial.is_some() {
        let before = workspace.read(&path)?;
        if before.info.mode() & 0o6000 != 0 || before.info.nlink() != 1 {
            return Err(failure("Cannot edit set-ID or multiply linked files."));
        }
        Some(before)
    } else {
        None
    };
    let Proposal {
        data,
        details,
        approval,
    } = propose(
        &args,
        &path,
        before.as_ref().map(|b| text(&b.data)).transpose()?,
        Scope::Workspace,
    )?;
    Ok(Box::new(Action {
        resources: vec![],
        details: Some(details),
        approval: Some(approval),
        execute: Box::new(move || {
            Box::pin(blocking(move || {
                let _guard = WRITES.lock().map_err(|_| Error::Internal)?;
                check_cancel(&workspace.cancel)?;
                let parent_relative = Path::new(&path)
                    .parent()
                    .and_then(|p| p.to_str())
                    .filter(|p| !p.is_empty())
                    .unwrap_or(".");
                let (parent, parent_info) = workspace.path(parent_relative, false)?;
                let staged = parent.join(format!(".exec-edit-{}", new_id()));
                let mut file = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .custom_flags(libc::O_NOFOLLOW)
                    .mode(0o600)
                    .open(&staged)?;
                let result = (|| {
                    file.write_all(&data)?;
                    if let Some(before) = &before {
                        std::os::unix::fs::chown(
                            &staged,
                            Some(before.info.uid()),
                            Some(before.info.gid()),
                        )?;
                        file.set_permissions(Permissions::from_mode(before.info.mode() & 0o777))?;
                    }
                    file.sync_all()?;
                    let (target, current) = workspace.path(&path, true)?;
                    if let Some(before) = &before {
                        if current.is_none() {
                            return Err(failure(
                                "File disappeared while approval was pending. Nothing was written to the target.",
                            ));
                        }
                        let latest = workspace.read(&path)?;
                        if !unchanged(&before.info, &latest.info) || before.data != latest.data {
                            return Err(failure(
                                "File changed while approval was pending. Nothing was written to the target; read it again.",
                            ));
                        }
                    } else if current.is_some() {
                        return Err(failure(
                            "New file path is no longer available. Nothing was overwritten.",
                        ));
                    }
                    let (_, latest_parent) = workspace.path(parent_relative, false)?;
                    if !same_file(
                        parent_info.as_ref().unwrap(),
                        latest_parent.as_ref().unwrap(),
                    ) {
                        return Err(failure(
                            "Parent directory changed. Nothing was written to the target.",
                        ));
                    }
                    check_cancel(&workspace.cancel)?;
                    if before.is_some() {
                        fs::rename(&staged, &target)?;
                    } else {
                        fs::hard_link(&staged, &target)?;
                    }
                    Ok(format!(
                        "Edited {}. Revision: {}",
                        quoted(&path),
                        revision(&data)
                    ))
                })();
                let _ = fs::remove_file(staged);
                result
            }))
        }),
    }))
}
// Resolve only completed, owned file results. Never join a session path onto a host directory.
pub(super) async fn load_session_source(
    files: &FileStore,
    file: &SessionFileRef,
) -> Result<String> {
    files
        .load_session_file(file.clone())
        .await
        .map_err(|_| failure("Session file is unreadable or failed integrity checks."))
}
async fn prepare_session(
    kind: Kind,
    args: &Arguments,
    context: ToolContext,
    files: &Arc<FileStore>,
) -> Result<Box<dyn PreparedTool>> {
    check_cancel(&context.cancel)?;
    let name = string(args, "path", 255)?;
    if !valid_session_file_name(&name) {
        return Err(failure(
            "Use a single safe ASCII basename for a session file.",
        ));
    }
    let current = context.session_files.current(&name);
    match kind {
        Kind::Read => {
            let (start, end) = line_range(args)?;
            let file = current
                .ok_or_else(|| failure("No session file with that name in this conversation."))?
                .clone();
            let files = files.clone();
            Ok(Box::new(Action {
                resources: vec![],
                details: None,
                approval: None,
                execute: Box::new(move || {
                    Box::pin(async move {
                        check_cancel(&context.cancel)?;
                        let source = load_session_source(&files, &file).await?;
                        check_cancel(&context.cancel)?;
                        Ok(read_lines(&source, &file.revision, start, end))
                    })
                }),
            }))
        }
        Kind::Edit => {
            let before = match current {
                None => None,
                Some(file) => Some(load_session_source(files, file).await?),
            };
            let proposal = propose(args, &name, before.as_deref(), Scope::Session)?;
            prepare_session_write(files, context, name, proposal).await
        }
        Kind::List | Kind::Search => unreachable!(),
    }
}

/// Prepare in memory only. The runner must accept approval and checkpoint this
/// resource before execute_output can store the immutable version.
pub(super) async fn prepare_session_write(
    files: &Arc<FileStore>,
    context: ToolContext,
    name: String,
    proposal: Proposal,
) -> Result<Box<dyn PreparedTool>> {
    check_cancel(&context.cancel)?;
    let resource = ResourceRef {
        id: new_id(),
        kind: ResourceKind::File,
        call_id: context.call_id,
    };
    let prepared = files
        .prepare(
            context.conversation_id,
            resource.id.clone(),
            name,
            proposal.data,
        )
        .await?;
    Ok(Box::new(SessionEdit {
        files: files.clone(),
        prepared,
        details: proposal.details,
        approval: proposal.approval,
        resource,
        cancel: context.cancel,
    }))
}
struct SessionEdit {
    files: Arc<FileStore>,
    prepared: PreparedFile,
    details: ToolDetails,
    approval: String,
    resource: ResourceRef,
    cancel: tokio_util::sync::CancellationToken,
}
#[async_trait]
impl PreparedTool for SessionEdit {
    fn details(&self) -> Option<ToolDetails> {
        Some(self.details.clone())
    }
    fn approval(&self) -> Option<&str> {
        Some(&self.approval)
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
            media: None,
            text: format!(
                "Edited session file {}. Revision: {}",
                quoted(&file.name),
                file.sha256
            ),
            details: Some(ToolDetails::SessionFile {
                file: SessionFileRef {
                    name: file.name,
                    revision: file.sha256,
                    file_id: file.id,
                },
            }),
        })
    }
}
fn list(workspace: &Workspace, path: &str) -> Result<String> {
    let (names, mut truncated) = workspace.entries(path)?;
    let (directory, _) = workspace.path(path, false)?;
    let mut output = String::new();
    for name in names {
        check_cancel(&workspace.cancel)?;
        let info = fs::symlink_metadata(directory.join(&name))?;
        let line = format!(
            "{}{}\n",
            quoted(&name),
            if info.is_dir() {
                "/"
            } else if info.file_type().is_symlink() {
                " [symlink; not followed]"
            } else {
                ""
            }
        );
        if output.len() + line.len() > OUTPUT_LIMIT - 256 {
            truncated = true;
            break;
        }
        output.push_str(&line);
    }
    if output.is_empty() {
        output.push_str("(empty directory)\n");
    }
    if truncated {
        output.push_str("[Listing truncated; choose a narrower directory.]");
    }
    Ok(output)
}
fn line_range(args: &Arguments) -> Result<(usize, usize)> {
    const MAX_LINE: u64 = 9_007_199_254_740_991;
    let start = integer(args, "start_line", 1, MAX_LINE, None)?;
    let end = integer(args, "end_line", start, (start + 399).min(MAX_LINE), None)?;
    Ok((start as usize, end as usize))
}
fn read_workspace_lines(
    workspace: &Workspace,
    path: &str,
    start: usize,
    end: usize,
) -> Result<String> {
    let mut number = 1;
    let mut selected = String::new();
    let hash = workspace.stream_text(path, |chunk| {
        if number > end {
            return;
        }
        for part in chunk.split_inclusive('\n') {
            if number >= start {
                // A prefix this large already forces the formatter to truncate.
                let remaining = OUTPUT_LIMIT - selected.len();
                let keep = part.floor_char_boundary(remaining.min(part.len()));
                selected.push_str(&part[..keep]);
                if keep < part.len() {
                    number = end + 1;
                    break;
                }
            }
            if part.ends_with('\n') {
                number += 1;
                if number > end {
                    break;
                }
            }
        }
    })?;
    Ok(render_lines(
        selected.split('\n'),
        &hash,
        start,
        end,
        number,
    ))
}
fn read_lines(source: &str, revision: &str, start: usize, end: usize) -> String {
    let lines: Vec<_> = source.split('\n').collect(); // session text is capped at 256 KiB
    render_lines(
        lines.iter().copied().skip(start - 1),
        revision,
        start,
        end,
        lines.len(),
    )
}
fn render_lines<'a>(
    lines: impl Iterator<Item = &'a str>,
    revision: &str,
    start: usize,
    end: usize,
    last: usize,
) -> String {
    if start > last {
        return format!(
            "Revision: {revision}\nRequested range is past end of file ({last} lines)."
        );
    }
    let mut output = format!("Revision: {revision}\n");
    for (number, line) in (start..=end).zip(lines) {
        let line = format!("{number}: {line}\n");
        if output.len() + line.len() > OUTPUT_LIMIT - 128 {
            output.push_str("[Output truncated at 32 KiB.]");
            break;
        }
        output.push_str(&line);
    }
    output
}
fn search(workspace: &Workspace, path: &str, query: &str) -> Result<String> {
    if !workspace.path(path, false)?.1.unwrap().is_dir() {
        return Err(failure("Choose a search directory."));
    }
    let mut pending = vec![(path.to_owned(), 0)];
    let mut visited = 0;
    let mut matches = 0;
    let mut output = String::new();
    let mut incomplete = false;
    let start = Instant::now();
    'scan: while let Some((directory, depth)) = pending.pop() {
        check_cancel(&workspace.cancel)?;
        if visited >= 2000 || start.elapsed() >= Duration::from_secs(5) {
            incomplete = true;
            break;
        }
        let (names, truncated) = match workspace.entries(&directory) {
            Ok(v) => v,
            Err(_) => {
                check_cancel(&workspace.cancel)?;
                incomplete = true;
                continue;
            }
        };
        incomplete |= truncated;
        for name in names {
            check_cancel(&workspace.cancel)?;
            visited += 1;
            if visited > 2000 || start.elapsed() >= Duration::from_secs(5) {
                incomplete = true;
                break 'scan;
            }
            if name.starts_with('.') || name == "node_modules" || name == "dist" {
                continue;
            }
            let child = if directory == "." {
                name
            } else {
                format!("{directory}/{name}")
            };
            let scan = (|| -> Result<bool> {
                if workspace.path(&child, false)?.1.unwrap().is_dir() {
                    if depth < 16 {
                        pending.push((child, depth + 1));
                    } else {
                        incomplete = true;
                    }
                    return Ok(false);
                }
                let file = workspace.read(&child)?;
                for (index, line) in text(&file.data)?.split('\n').enumerate() {
                    if !line.contains(query) {
                        continue;
                    }
                    let line = format!("{}:{}: {line}\n", quoted(&child), index + 1);
                    if matches >= 100 || output.len() + line.len() > OUTPUT_LIMIT - 256 {
                        return Ok(true);
                    }
                    output.push_str(&line);
                    matches += 1;
                }
                Ok(false)
            })();
            match scan {
                Ok(true) => {
                    incomplete = true;
                    break 'scan;
                }
                Err(_) => {
                    check_cancel(&workspace.cancel)?;
                    incomplete = true;
                }
                _ => {}
            }
        }
    }
    if output.is_empty() {
        output.push_str("No matches in searched files.\n");
    }
    if incomplete {
        output.push_str("[Search incomplete: limits reached or unreadable, oversized, binary, or linked files skipped.]");
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn standalone_scopes_never_fall_back_on_invalid_input() {
        let root = tempfile::tempdir().unwrap();
        let context = ToolContext::idle(
            new_id(),
            "fake".into(),
            None,
            root.path().to_str().unwrap().into(),
            None,
        );
        for tool in create_file_tools() {
            let mut args = match tool.definition().name.as_str() {
                "read_file" => json!({"path":"file","start_line":1,"end_line":1}),
                "edit_file" => {
                    json!({"path":"file","expected_revision":"new","old_text":"","new_text":"x"})
                }
                _ => continue,
            };
            let prepare = |args: &serde_json::Value| {
                tool.prepare(args.as_object().unwrap().clone(), context.clone())
            };
            assert!(prepare(&args).await.is_ok());
            for scope in [json!(null), json!("workspace")] {
                args["scope"] = scope;
                assert!(prepare(&args).await.is_ok());
            }
            for scope in [
                json!("session"),
                json!(""),
                json!("other"),
                json!(false),
                json!(0),
                json!([]),
            ] {
                args["scope"] = scope;
                assert!(
                    prepare(&args).await.is_err(),
                    "unexpected scope accepted: {args}"
                );
            }
        }
    }

    #[test]
    fn session_proposal_labels_exact_text_and_allows_only_non_html_to_be_empty() {
        let before = "line 1\n\"line 2\"\n";
        let args = json!({"expected_revision": revision(before.as_bytes()), "old_text":before, "new_text":""});
        let args = args.as_object().unwrap();
        let edit = propose(args, "notes.txt", Some(before), Scope::Session).unwrap();
        assert!(edit.data.is_empty());
        assert!(
            edit.approval
                .starts_with("Edit session file \"notes.txt\"\n")
        );
        assert!(edit.approval.ends_with(&format!(
            "Replace exact text:\n{}\nWith:\n\"\"",
            quoted(before)
        )));
        assert!(
            matches!(edit.details, ToolDetails::Edit { path, .. } if path == "session:notes.txt")
        );
        assert!(propose(args, "widget.html", Some(before), Scope::Session).is_err());
        let create = json!({"expected_revision":"new", "old_text":"", "new_text":""});
        assert!(
            propose(
                create.as_object().unwrap(),
                "notes.txt",
                None,
                Scope::Session
            )
            .is_ok()
        );
    }
}
