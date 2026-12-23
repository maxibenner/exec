use super::{edit_diff::Patch, workspace::*, *};
use crate::{check_cancel, files::FileStore, storage::same_file};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    ffi::{OsStr, OsString},
    fs::{self, File, OpenOptions, Permissions},
    io,
    os::unix::{
        ffi::{OsStrExt, OsStringExt},
        fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    sync::Mutex,
};
use tokio_util::sync::CancellationToken;

const PAGE: usize = 32 * 1024 - 512;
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
}
pub fn create_file_tools() -> Vec<Arc<dyn Tool>> {
    file_tools(true)
}
pub(crate) fn create_persistent_file_tools(
    workspace_tools: bool,
    _files: Arc<FileStore>,
) -> Vec<Arc<dyn Tool>> {
    file_tools(workspace_tools)
}
fn file_tools(workspace_enabled: bool) -> Vec<Arc<dyn Tool>> {
    [Kind::List, Kind::Read, Kind::Search, Kind::Edit]
        .into_iter()
        .map(|kind| {
            Arc::new(FileTool {
                kind,
                workspace_enabled,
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
        Some(self.definition())
    }
    fn definition(&self) -> ToolDefinition {
        let (name, description, properties, required) = match self.kind {
            Kind::List => (
                "list_files",
                "List one directory in name order. Use . for the working directory. Pass next_cursor as cursor for another page.",
                json!({"path":{"type":"string"},"cursor":{"type":"string"}}),
                vec!["path"],
            ),
            Kind::Read => (
                "read_file",
                "Read a page from zero-based byte offset (optional length in bytes) or inclusive one-based start_line/end_line. Continue with next_offset. Returns raw UTF-8 or base64 for binary data.",
                json!({"path":{"type":"string"},"offset":{"type":"integer","minimum":0},"length":{"type":"integer","minimum":1},"start_line":{"type":"integer","minimum":1},"end_line":{"type":"integer","minimum":1},"encoding":{"type":"string","enum":["utf8","base64"]}}),
                vec!["path"],
            ),
            Kind::Search => (
                "search_text",
                "Find a case-sensitive literal in a file or directory tree, including hidden files. One hit per matching line, with byte offset. Pass next_cursor as cursor to continue.",
                json!({"path":{"type":"string"},"query":{"type":"string","minLength":1},"cursor":{"type":"integer","minimum":0}}),
                vec!["path", "query"],
            ),
            Kind::Edit => (
                "edit_file",
                "Create a file (including parents), replace a unique old_text, or splice at zero-based offset (delete_bytes defaults to 0). Supply either new_text or source_path for streamed file contents. Manual mode reviews the diff.",
                json!({"path":{"type":"string"},"old_text":{"type":"string"},"new_text":{"type":"string"},"source_path":{"type":"string"},"offset":{"type":"integer","minimum":0},"delete_bytes":{"type":"integer","minimum":0}}),
                vec!["path"],
            ),
        };
        ToolDefinition {
            name: name.into(),
            description: description.into(),
            parameters: schema(properties, &required),
        }
    }

    async fn prepare(
        &self,
        mut args: Arguments,
        mut context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        check_cancel(&context.cancel)?;
        let definition = self.definition();
        let properties = &definition.parameters["properties"];
        if let Some(key) = args.keys().find(|k| properties.get(*k).is_none()) {
            return Err(failure(format!(
                "Unexpected {} argument: {key}.",
                definition.name
            )));
        }
        args.retain(|_, v| !v.is_null());
        if !self.workspace_enabled {
            context.workspace.clear();
            context.shell_enabled = false;
        }
        let path = take_string(&mut args, "path")?;
        if path.is_empty() {
            return Err(failure("path must not be empty."));
        }
        let kind = self.kind;
        if matches!(kind, Kind::Edit) {
            return blocking(move || prepare_edit(args, path, context)).await;
        }
        Ok(Box::new(Action {
            resources: vec![],
            approval: None,
            details: None,
            execute: Box::new(move || {
                Box::pin(blocking(move || {
                    check_cancel(&context.cancel)?;
                    let root = resolve(&context, &path, false)?;
                    match kind {
                        Kind::List => list(&root, &args, &context.cancel),
                        Kind::Read => read(&Snapshot::open(&root)?, &args, &context.cancel),
                        Kind::Search => search(&root, &path, &args, &context),
                        Kind::Edit => unreachable!(),
                    }
                }))
            }),
        }))
    }
}

fn take_string(args: &mut Arguments, name: &str) -> Result<String> {
    match args.remove(name) {
        Some(Value::String(s)) => Ok(s),
        _ => Err(failure(format!("{name} must be a string."))),
    }
}

fn read(file: &Snapshot, args: &Arguments, cancel: &CancellationToken) -> Result<String> {
    let len = file.info.len();
    let mut offset = integer(args, "offset", 0, u64::MAX, Some(0))?;
    let length = integer(args, "length", 1, u64::MAX, Some(u64::MAX))?;
    let explicit_base64 = match args.get("encoding") {
        None => false,
        Some(v) if v == "utf8" => false,
        Some(v) if v == "base64" => true,
        _ => return Err(failure("encoding must be utf8 or base64.")),
    };
    let mut lines = None;
    if args.contains_key("start_line") || args.contains_key("end_line") {
        if args.contains_key("offset") {
            return Err(failure("Choose offset or line numbers, not both."));
        }
        let start = integer(args, "start_line", 1, u64::MAX, Some(1))?;
        let end = integer(args, "end_line", start, u64::MAX, Some(u64::MAX))?;
        lines = Some(end - start + 1);
        let mut line = 1;
        let mut buf = vec![0; 64 * 1024];
        while line < start && offset < len {
            check_cancel(cancel)?;
            let n = (len - offset).min(buf.len() as u64) as usize;
            file.read(offset, &mut buf[..n])?;
            for b in &buf[..n] {
                offset += 1;
                if *b == b'\n' {
                    line += 1;
                    if line == start {
                        break;
                    }
                }
            }
        }
    }
    check_cancel(cancel)?;
    if offset > len {
        return Err(failure(format!(
            "Offset {offset} is past end of file ({len} bytes)."
        )));
    }
    let count = length.min(len - offset).min((PAGE / 4 * 3) as u64) as usize;
    let mut bytes = vec![0; count];
    file.read(offset, &mut bytes)?;
    file.verify("during reading")?;
    if let Some(mut left) = lines {
        for (i, b) in bytes.iter().enumerate() {
            if *b == b'\n' {
                left -= 1;
                if left == 0 {
                    bytes.truncate(i + 1);
                    break;
                }
            }
        }
    }
    // Don't split a UTF-8 character at a page boundary. An explicit range
    // cutting a character, or invalid text, is still available byte-for-byte.
    let text = if explicit_base64 || bytes.contains(&0) {
        None
    } else {
        match std::str::from_utf8(&bytes) {
            Ok(s) => Some(s),
            Err(e)
                if e.error_len().is_none()
                    && e.valid_up_to() > 0
                    && (count as u64) < length.min(len - offset) =>
            {
                std::str::from_utf8(&bytes[..e.valid_up_to()]).ok()
            }
            Err(_) => None,
        }
    };
    let (encoding, body, read) = match text {
        Some(s) => ("utf8", s.to_owned(), s.len()),
        None => ("base64", STANDARD.encode(&bytes), bytes.len()),
    };
    let next = offset + read as u64;
    Ok(format!(
        "offset: {offset}; bytes: {read}; size: {len}; encoding: {encoding}; next_offset: {next}; eof: {}\n{body}",
        next == len
    ))
}

// Select the smallest page *after* the cursor from all entries, not a
// filesystem-order prefix. Bounded even for very wide directories.
fn names(
    dir: &Path,
    after: Option<&OsStr>,
    cancel: &CancellationToken,
) -> Result<(BTreeSet<OsString>, bool)> {
    let mut names = BTreeSet::new();
    let mut more = false;
    for entry in fs::read_dir(dir).map_err(io_error("List", dir))? {
        check_cancel(cancel)?;
        let name = entry.map_err(io_error("List", dir))?.file_name();
        if after.is_some_and(|s| name.as_os_str() <= s) {
            continue;
        }
        names.insert(name);
        if names.len() > 512 {
            names.pop_last();
            more = true;
        }
    }
    Ok((names, more))
}
fn list(dir: &Path, args: &Arguments, cancel: &CancellationToken) -> Result<String> {
    let after = args
        .get("cursor")
        .map(|v| {
            v.as_str()
                .and_then(|s| URL_SAFE_NO_PAD.decode(s).ok())
                .map(OsString::from_vec)
                .ok_or_else(|| failure("Invalid list cursor."))
        })
        .transpose()?;
    let (names, mut more) = names(dir, after.as_deref(), cancel)?;
    let mut out = String::new();
    let mut last = OsString::new();
    for name in names {
        check_cancel(cancel)?;
        let suffix = match fs::symlink_metadata(dir.join(&name)) {
            Ok(info) if info.is_dir() => "/".into(),
            Ok(info) if info.is_symlink() => " [symlink; not followed]".into(),
            Ok(_) => String::new(),
            Err(e) => format!(" [stat failed: {e}]"),
        };
        let line = format!("{name:?}{suffix}\n");
        if out.len() + line.len() > PAGE {
            more = true;
            break;
        }
        out.push_str(&line);
        last = name;
    }
    if more {
        out.push_str(&format!(
            "next_cursor: {}",
            URL_SAFE_NO_PAD.encode(last.as_bytes())
        ));
    } else {
        out.push_str("end: true");
    }
    Ok(out)
}

/// Shared literal scanner. Prefix links retain matches across I/O chunks
/// and detect overlapping occurrences without buffering the current line.
struct Literal<'a> {
    needle: &'a [u8],
    prefix: Vec<usize>,
}
impl<'a> Literal<'a> {
    fn new(needle: &'a str) -> Self {
        let needle = needle.as_bytes();
        let mut prefix = vec![0; needle.len()];
        for i in 1..needle.len() {
            let mut j = prefix[i - 1];
            while j > 0 && needle[j] != needle[i] {
                j = prefix[j - 1];
            }
            prefix[i] = j + usize::from(needle[j] == needle[i]);
        }
        Self { needle, prefix }
    }
    fn scan(
        &self,
        input: &Input,
        cancel: &CancellationToken,
        mut hit: impl FnMut(u64, u64) -> Result<bool>,
    ) -> Result<()> {
        let (mut matched, mut offset, mut line) = (0, 0u64, 1u64);
        input.visit(0..input.len(), cancel, |bytes| {
            for &b in bytes {
                while matched > 0 && self.needle[matched] != b {
                    matched = self.prefix[matched - 1];
                }
                matched += usize::from(self.needle[matched] == b);
                offset += 1;
                if matched == self.needle.len() {
                    if !hit(offset - matched as u64, line)? {
                        return Ok(false);
                    }
                    matched = self.prefix[matched - 1];
                }
                line += u64::from(b == b'\n');
            }
            Ok(true)
        })
    }
}

fn search(root: &Path, label: &str, args: &Arguments, ctx: &ToolContext) -> Result<String> {
    let query = args
        .get("query")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && !s.contains(['\n', '\r']))
        .ok_or_else(|| failure("Search requires a nonempty single-line literal."))?;
    let literal = Literal::new(query);
    let cursor = integer(args, "cursor", 0, u64::MAX, Some(0))?;
    let mut seen = 0;
    let mut output = String::new();
    let mut full = false;
    // A name page at a time, depth-first; don't hold directory descriptors
    // open while walking children. Cursors count hits and reported skips.
    let mut pending = vec![(root.to_owned(), None::<OsString>)];
    while let Some((path, after)) = pending.pop() {
        check_cancel(&ctx.cancel)?;
        let mut emit = |line: String| {
            if seen >= cursor {
                if !output.is_empty() && output.len() + line.len() > PAGE {
                    full = true;
                    return false;
                }
                output.push_str(&line);
            }
            seen += 1;
            true
        };
        let rel = path.strip_prefix(root).unwrap();
        let display = if rel.as_os_str().is_empty() {
            PathBuf::from(label)
        } else if label == "." {
            rel.to_owned()
        } else {
            Path::new(label).join(rel)
        };
        let scan = (|| -> Result<()> {
            let info = fs::symlink_metadata(&path).map_err(io_error("Stat", &path))?;
            if info.is_symlink() {
                return Err(failure("symlink; not followed"));
            }
            if !ctx.shell_enabled {
                resolve(
                    ctx,
                    path.to_str().ok_or_else(|| failure("non-UTF-8 path"))?,
                    false,
                )?;
            }
            if info.is_dir() {
                let (entries, more) = names(&path, after.as_deref(), &ctx.cancel)?;
                if more {
                    pending.push((path.clone(), entries.last().cloned()));
                }
                pending.extend(
                    entries
                        .into_iter()
                        .rev()
                        .map(|name| (path.join(name), None)),
                );
                return Ok(());
            }
            let input = Input::File(Snapshot::open(&path)?);
            let mut previous = 0;
            literal.scan(&input, &ctx.cancel, |offset, line| {
                if line == previous {
                    return Ok(true);
                }
                previous = line;
                let Input::File(file) = &input else {
                    unreachable!()
                };
                let start = offset.saturating_sub(100);
                let mut buf = vec![0; (input.len() - start).min(360) as usize];
                file.read(start, &mut buf)?;
                let mid = (offset - start) as usize;
                let left = buf[..mid]
                    .iter()
                    .rposition(|&b| b == b'\n')
                    .map_or(0, |i| i + 1);
                let right = buf[mid..]
                    .iter()
                    .position(|&b| b == b'\n')
                    .map_or(buf.len(), |i| mid + i);
                let text = String::from_utf8_lossy(&buf[left..right]);
                Ok(emit(format!(
                    "{display:?}:{line}: {text} [byte {offset}]\n"
                )))
            })?;
            input.verify("during search")
        })();
        if let Err(e) = scan {
            check_cancel(&ctx.cancel)?;
            emit(format!("Skipped {display:?}: {e}\n"));
        }
        if full {
            break;
        }
    }
    if full {
        output.push_str(&format!("next_cursor: {seen}"));
    } else {
        if seen == 0 {
            output.push_str("No matches.\n");
        }
        output.push_str("end: true");
    }
    Ok(output)
}

fn prepare_edit(
    mut args: Arguments,
    name: String,
    context: ToolContext,
) -> Result<Box<dyn PreparedTool>> {
    let target = resolve(&context, &name, true)?;
    let before = match fs::symlink_metadata(&target) {
        Ok(info) => {
            if info.mode() & 0o6000 != 0 || info.nlink() != 1 {
                return Err(failure(format!(
                    "Cannot edit set-ID or multiply linked file {name:?}."
                )));
            }
            Input::File(Snapshot::open(&target)?)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Input::Text(String::new()),
        Err(e) => return Err(io_error("Stat", &target)(e)),
    };
    let create = matches!(before, Input::Text(_));
    let insert = match (
        args.contains_key("new_text"),
        args.contains_key("source_path"),
    ) {
        (true, false) => Input::Text(take_string(&mut args, "new_text")?),
        (false, true) => {
            let source = resolve(&context, &take_string(&mut args, "source_path")?, false)?;
            Input::File(Snapshot::open(&source)?)
        }
        _ => return Err(failure("Supply exactly one of new_text or source_path.")),
    };
    let replaced = if args.contains_key("offset") {
        if args.contains_key("old_text") {
            return Err(failure("Specify either old_text or offset."));
        }
        let at = integer(&args, "offset", 0, before.len(), None)?;
        let delete = integer(&args, "delete_bytes", 0, before.len() - at, Some(0))?;
        at..at + delete
    } else {
        if args.contains_key("delete_bytes") {
            return Err(failure("delete_bytes requires an offset."));
        }
        let old = if args.contains_key("old_text") {
            take_string(&mut args, "old_text")?
        } else {
            String::new()
        };
        if old.is_empty() {
            if before.len() != 0 {
                return Err(failure(format!(
                    "{name:?} already exists. Supply old_text or offset."
                )));
            }
            0..0
        } else {
            let mut found = None;
            let mismatch = || {
                failure(format!(
                    "{name:?}: old_text must match exactly once, including overlapping matches."
                ))
            };
            Literal::new(&old).scan(&before, &context.cancel, |at, _| {
                if found.replace(at).is_some() {
                    return Err(mismatch());
                }
                Ok(true)
            })?;
            let at = found.ok_or_else(mismatch)?;
            if matches!(&insert,Input::Text(s) if *s==old) {
                return Err(failure("Edit is unchanged."));
            }
            at..at + old.len() as u64
        }
    };
    if !create && replaced.is_empty() && insert.len() == 0 {
        return Err(failure("Edit is unchanged."));
    }
    let label = if target.starts_with(&context.session_dir) && context.session_dir.is_absolute() {
        context.portable_path(&target)
    } else {
        name.clone()
    };
    let patch = Patch {
        before,
        replaced,
        insert,
    };
    let mut review = patch.review(&context, &label)?;
    patch.before.verify("during preparation")?;
    patch.insert.verify("during preparation")?;
    let (diff, truncated) = review.summary(&context);
    let mut approval = format!(
        "{} {label:?}\nReplace bytes {}..{} with {} bytes.\n{diff}",
        if create { "Create" } else { "Edit" },
        patch.replaced.start,
        patch.replaced.end,
        patch.insert.len()
    );
    if let Some(full) = review.full_path() {
        approval.push_str(&format!("\nOpen full diff: {}", full.display()));
    }
    Ok(Box::new(Action {
        resources: vec![],
        approval: Some(approval),
        details: Some(ToolDetails::Edit {
            path: label.clone(),
            diff,
            truncated,
        }),
        execute: Box::new(move || {
            Box::pin(blocking(move || {
                commit(&context, &name, &target, &patch)?;
                let mut result = format!("Edited {label:?}.");
                if let Some(full) = review.full_path()
                    && context.session_dir.is_absolute()
                {
                    result.push_str(&format!(" Full diff: {}", context.portable_path(full)));
                    review.retain();
                }
                Ok(result)
            }))
        }),
    }))
}

fn commit(ctx: &ToolContext, name: &str, target: &Path, patch: &Patch) -> Result<()> {
    let validate = || -> Result<()> {
        check_cancel(&ctx.cancel)?;
        if resolve(ctx, name, true)? != target {
            return Err(failure(format!(
                "{name:?} changed while approval was pending."
            )));
        }
        match &patch.before {
            Input::File(file) => file.verify("while approval was pending")?,
            Input::Text(_) => match fs::symlink_metadata(target) {
                Ok(_) => {
                    return Err(failure(format!(
                        "New file path {name:?} is no longer available. Nothing was overwritten."
                    )));
                }
                Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                Err(e) => return Err(io_error("Stat", target)(e)),
            },
        }
        patch.insert.verify("while approval was pending")
    };
    validate()?;
    let parent = target
        .parent()
        .ok_or_else(|| failure("Choose a file, not a filesystem root."))?;
    fs::create_dir_all(parent).map_err(io_error("Create directories", parent))?;
    validate()?;
    let directory = fs::metadata(parent).map_err(io_error("Stat", parent))?;
    let staged = parent.join(format!(".exec-edit-{}", new_id()));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&staged)
        .map_err(io_error("Stage", target))?;
    let result = (|| {
        patch.write(0..patch.before.len(), &mut file, &ctx.cancel, target)?;
        if let Input::File(before) = &patch.before {
            preserve_metadata(before, &file).map_err(io_error("Preserve metadata", target))?;
        }
        file.sync_all().map_err(io_error("Sync", target))?;
        // Serialize only the final check and atomic publish, not the copy.
        let _guard = WRITES.lock().map_err(|_| Error::Internal)?;
        validate()?;
        if !same_file(
            &directory,
            &fs::metadata(parent).map_err(io_error("Stat", parent))?,
        ) {
            return Err(failure(format!("Parent directory of {name:?} changed.")));
        }
        check_cancel(&ctx.cancel)?;
        if matches!(patch.before, Input::File(_)) {
            fs::rename(&staged, target).map_err(io_error("Replace", target))
        } else {
            fs::hard_link(&staged, target).map_err(io_error("Create", target))
        }
    })();
    let _ = fs::remove_file(staged);
    result
}

fn preserve_metadata(before: &Snapshot, staged: &File) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    #[cfg(target_os = "macos")]
    {
        // SAFETY: both descriptors remain open for the duration of fcopyfile.
        if unsafe {
            libc::fcopyfile(
                before.file.as_raw_fd(),
                staged.as_raw_fd(),
                std::ptr::null_mut(),
                libc::COPYFILE_ACL | libc::COPYFILE_XATTR,
            )
        } != 0
        {
            return Err(io::Error::last_os_error());
        }
    }
    // SAFETY: the freshly created descriptor is owned by this operation.
    if unsafe { libc::fchown(staged.as_raw_fd(), before.info.uid(), before.info.gid()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    staged.set_permissions(Permissions::from_mode(before.info.mode() & 0o777))?;
    #[cfg(target_os = "linux")]
    copy_attributes(&before.file, staged)?;
    Ok(())
}

/// Linux stores the access ACL with xattrs. Do not copy privilege-bearing
/// attributes (notably security.capability) onto edited code.
#[cfg(target_os = "linux")]
fn copy_attributes(source: &File, dest: &File) -> io::Result<()> {
    use std::{ffi::CStr, os::fd::AsRawFd};
    let fd = source.as_raw_fd();
    // SAFETY: descriptors remain open, attribute names are NUL-terminated,
    // and each buffer is writable for exactly the length passed to libc.
    unsafe {
        let size = libc::flistxattr(fd, std::ptr::null_mut(), 0);
        if size < 0 {
            let error = io::Error::last_os_error();
            return if error.raw_os_error() == Some(libc::ENOTSUP) {
                Ok(())
            } else {
                Err(error)
            };
        }
        if size == 0 {
            return Ok(());
        }
        let mut names = vec![0u8; size as usize];
        let size = libc::flistxattr(fd, names.as_mut_ptr().cast(), names.len());
        if size < 0 {
            return Err(io::Error::last_os_error());
        }
        for name in names[..size as usize].split_inclusive(|&b| b == 0) {
            if !name.starts_with(b"user.") && name != b"system.posix_acl_access\0" {
                continue;
            }
            let name = CStr::from_bytes_with_nul(name).map_err(|_| io::ErrorKind::InvalidData)?;
            let n = libc::fgetxattr(fd, name.as_ptr(), std::ptr::null_mut(), 0);
            if n < 0 {
                return Err(io::Error::last_os_error());
            }
            let mut value = vec![0u8; (n as usize).max(1)];
            let n = libc::fgetxattr(fd, name.as_ptr(), value.as_mut_ptr().cast(), value.len());
            if n < 0
                || libc::fsetxattr(
                    dest.as_raw_fd(),
                    name.as_ptr(),
                    value.as_ptr().cast(),
                    n as usize,
                    0,
                ) != 0
            {
                return Err(io::Error::last_os_error());
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn prepare(ctx: &ToolContext, kind: Kind, args: Value) -> Result<Box<dyn PreparedTool>> {
        FileTool {
            kind,
            workspace_enabled: true,
        }
        .prepare(args.as_object().unwrap().clone(), ctx.clone())
        .await
    }

    #[tokio::test]
    async fn streamed_session_review_and_source_are_pinned_until_approval() {
        let session = tempfile::tempdir().unwrap();
        let workspace = tempfile::tempdir().unwrap();
        let mut ctx = ToolContext::idle(
            new_id(),
            "fake".into(),
            None,
            workspace.path().display().to_string(),
            None,
        );
        ctx.session_dir = session.path().to_owned();
        let src = workspace.path().join("big");
        let dest = session.path().join("dossier/猫 1.ts");
        let data = "1234567890\n".repeat(105_000);
        fs::write(&src, &data).unwrap();
        let create = || {
            prepare(
                &ctx,
                Kind::Edit,
                json!({"path":"$SESSION/dossier/猫 1.ts","source_path":"big"}),
            )
        };
        let refused = create().await.unwrap();
        assert!(refused.resources().is_empty());
        assert!(!dest.parent().unwrap().exists());
        let review = PathBuf::from(
            refused
                .approval()
                .unwrap()
                .split_once("Open full diff: ")
                .unwrap()
                .1,
        );
        assert!(review.starts_with(session.path()));
        assert!(
            fs::read_to_string(&review)
                .unwrap()
                .ends_with("+1234567890\n")
        );
        drop(refused);
        assert!(!review.exists());
        let stale = create().await.unwrap();
        fs::write(&src, "changed").unwrap();
        assert!(stale.execute().await.is_err());
        assert!(!dest.exists());
        fs::write(&src, &data).unwrap();
        let result = create().await.unwrap().execute().await.unwrap();
        let diff = result.split_once("Full diff: ").unwrap().1;
        assert!(ctx.resolve_path(diff, false).unwrap().is_file());
        assert_eq!(fs::read_to_string(&dest).unwrap(), data);
        ctx.workspace.clear();
        prepare(
            &ctx,
            Kind::Edit,
            json!({"path":"dossier/猫 1.ts","offset":3,"delete_bytes":3,"new_text":"XYZ"}),
        )
        .await
        .unwrap()
        .execute()
        .await
        .unwrap();
        for (kind, args, expected) in [
            (
                Kind::Read,
                json!({"path":"dossier/猫 1.ts","length":10}),
                "123XYZ7890",
            ),
            (Kind::List, json!({"path":"dossier"}), "猫 1.ts"),
            (
                Kind::Search,
                json!({"path":"dossier","query":"XYZ"}),
                "[byte 3]",
            ),
        ] {
            let out = prepare(&ctx, kind, args)
                .await
                .unwrap()
                .execute()
                .await
                .unwrap();
            assert!(out.contains(expected));
        }
        let absolute = json!({"path":src,"length":3});
        assert!(
            prepare(&ctx, Kind::Read, absolute.clone())
                .await
                .unwrap()
                .execute()
                .await
                .is_err()
        );
        ctx.shell_enabled = true;
        assert!(
            prepare(&ctx, Kind::Read, absolute)
                .await
                .unwrap()
                .execute()
                .await
                .unwrap()
                .ends_with("123")
        );
    }
}
