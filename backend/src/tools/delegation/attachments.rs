use super::*;
use std::path::{Path, PathBuf};
use tokio::io::AsyncReadExt;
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
    let mut files = Vec::new();
    for path in paths {
        check_cancel(cancel)?;
        let source = root.join(&path);
        let name = path.rsplit('/').next().unwrap().to_owned();
        let chunks = stream(source, cancel);
        files.push(manager.upload_stream(destination, name, chunks).await?);
    }
    Ok(files)
}

fn stream(
    path: PathBuf,
    cancel: &CancellationToken,
) -> impl futures_util::Stream<Item = Result<bytes::Bytes>> {
    async_stream::try_stream! {
        let (file, size) = blocking(move || crate::files::open_regular(&path)
            .map_err(|e| failure(format!("Open attachment {}: {e}", path.display())))).await?;
        let file = tokio::fs::File::from_std(file);
        let before = file.metadata().await?;
        // Stop at the initial length even if another process keeps appending.
        let mut reader = file.take(size);
        let mut buffer = vec![0; 128 * 1024];
        while reader.limit() > 0 {
            check_cancel(cancel)?;
            let count = reader.read(&mut buffer).await?;
            if count == 0 {
                Err(failure("Attachment changed during copy."))?;
            }
            yield bytes::Bytes::copy_from_slice(&buffer[..count]);
        }
        check_cancel(cancel)?;
        if before.len() != size || !crate::storage::unchanged(&before, &reader.get_ref().metadata().await?) {
            Err(failure("Attachment changed during copy."))?;
        }
    }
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
    #[tokio::test]
    async fn copies_reject_escapes_links_and_cancellation() {
        use futures_util::TryStreamExt;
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
        let cancel = CancellationToken::new();
        assert!(
            stream(dir.join("link/file"), &cancel)
                .try_collect::<Vec<_>>()
                .await
                .is_err()
        );
        cancel.cancel();
        assert!(matches!(
            stream(dir.join("file"), &cancel)
                .try_collect::<Vec<_>>()
                .await,
            Err(Error::Cancelled)
        ));
    }
}
