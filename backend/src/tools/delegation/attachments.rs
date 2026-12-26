use super::*;
use std::{
    io::Read,
    path::{Path, PathBuf},
};
use tokio_util::sync::CancellationToken;

pub(super) fn parse(args: &Arguments) -> Result<Vec<String>> {
    // OpenAI's strict schema uses null for omitted properties inside batch items.
    let Some(value) = args.get("attachments").filter(|v| !v.is_null()) else {
        return Ok(vec![]);
    };
    let paths = value
        .as_array()
        .filter(|v| v.len() <= MAX_MESSAGE_FILES)
        .ok_or_else(|| failure("Supply at most four attachment paths per task."))?;
    paths
        .iter()
        .map(|value| {
            value
                .as_str()
                .and_then(|path| path.strip_prefix("$SESSION/"))
                .filter(|path| path.split('/').all(valid_file_name))
                .map(str::to_owned)
                .ok_or_else(|| failure("Attachments must be regular files under $SESSION/."))
        })
        .collect()
}

pub(super) async fn send(
    manager: &Arc<AgentManager>,
    destination: &str,
    root: &Path,
    paths: Vec<String>,
    cancel: &CancellationToken,
) -> Result<Vec<FileRef>> {
    let mut remaining = MAX_FILE_BYTES;
    let mut files = Vec::new();
    for path in paths {
        check_cancel(cancel)?;
        let source = root.join(&path);
        let name = path.rsplit('/').next().unwrap().to_owned();
        let bytes = blocking(move || read(&source, remaining)).await?;
        remaining -= bytes.len();
        check_cancel(cancel)?;
        files.push(manager.upload_file(destination, name, bytes).await?);
    }
    Ok(files)
}

fn read(path: &Path, remaining: usize) -> Result<Vec<u8>> {
    let (file, size) = crate::files::open_regular(path)
        .map_err(|e| failure(format!("Open attachment {}: {e}", path.display())))?;
    if size > remaining as u64 {
        return Err(failure("Delegation attachments exceed 32 MiB."));
    }
    let before = file.metadata()?;
    let mut bytes = Vec::with_capacity(size as usize);
    (&file).take(size).read_to_end(&mut bytes)?;
    if bytes.len() as u64 != size || !crate::storage::unchanged(&before, &file.metadata()?) {
        return Err(failure("Attachment changed during copy."));
    }
    Ok(bytes)
}

pub(super) async fn collect(
    manager: &Arc<AgentManager>,
    parent: &str,
    session: PathBuf,
) -> Result<Vec<FileRef>> {
    let outbox = session.join("outbox");
    let paths = blocking(move || {
        match outbox.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
            Ok(m) if m.is_dir() => (),
            _ => return Err(failure("Expected a real child outbox directory.")),
        }
        let mut paths = Vec::new();
        for entry in fs::read_dir(outbox)? {
            let entry = entry?;
            let name = entry
                .file_name()
                .into_string()
                .map_err(|_| failure("Invalid outbox filename."))?;
            if paths.len() >= MAX_MESSAGE_FILES
                || !valid_file_name(&name)
                || !entry.file_type()?.is_file()
            {
                return Err(failure(
                    "Return at most four regular files directly in $SESSION/outbox/.",
                ));
            }
            paths.push(format!("outbox/{name}"));
        }
        paths.sort();
        Ok(paths)
    })
    .await?;
    // Finish copying a completed child's results even if cancellation arrives during cleanup.
    send(manager, parent, &session, paths, &CancellationToken::new()).await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn copies_reject_escapes_links_and_over_budget_files() {
        for path in [
            "$SESSION/../secret",
            "$SESSION//etc/hosts",
            "/etc/hosts",
            "$WORKSPACE/file",
        ] {
            let args = serde_json::json!({"attachments":[path]});
            assert!(parse(args.as_object().unwrap()).is_err());
        }
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        fs::write(dir.join("file"), "abc").unwrap();
        std::os::unix::fs::symlink(&dir, dir.join("link")).unwrap();
        assert!(read(&dir.join("link/file"), 3).is_err());
        assert!(read(&dir.join("file"), 2).is_err());
        assert_eq!(read(&dir.join("file"), 3).unwrap(), b"abc");
    }
}
