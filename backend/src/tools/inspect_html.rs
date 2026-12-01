//! Private preflight. Only the packaged agent knows its matching helper digest.
use super::*;
use crate::{check_cancel, files::FileStore};
use serde::Deserialize;
use std::{path::PathBuf, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
};
use tokio_util::sync::CancellationToken;

const UNAVAILABLE: &str =
    "Private WebKit inspection is unavailable on this host. read_html remains source-only.";
const MAX_RESULT: u64 = 8192;

struct Inspect(Arc<FileStore>);
pub fn create_inspect_html_tool(files: Arc<FileStore>) -> Arc<dyn Tool> {
    Arc::new(Inspect(files))
}

fn packaged_helper() -> Option<PathBuf> {
    if !cfg!(target_os = "macos") || option_env!("EXEC_HTML_INSPECT_SHA256").is_none() {
        return None;
    }
    let agent = std::env::current_exe().ok()?.canonicalize().ok()?;
    if !agent.ends_with("Contents/MacOS/exec-agent") {
        return None;
    }
    let contents = agent.parent()?.parent()?;
    if contents.parent()?.extension()? != "app" {
        return None;
    }
    let path = contents.join("Helpers/HTMLInspect.app/Contents/MacOS/exec-html-inspect");
    if path.canonicalize().ok()? != path || !path.is_file() {
        return None;
    }
    Some(path)
}

#[async_trait]
impl Tool for Inspect {
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "inspect_html".into(),
            description: "Optionally render an exact current HTML draft privately in offline WebKit. Returns a bounded sample of untrusted rendered text, layout dimensions (CSS pixels), and observed event counts, not a screenshot or a published widget. A zero count is not proof of success. Use read_html for source only.".into(),
            parameters: schema(serde_json::json!({"name":{"type":"string","maxLength":255}, "revision":{"type":"string","pattern":"^[0-9a-f]{64}$"}}), &["name", "revision"]),
        }
    }
    fn availability(&self, _: &ToolContext) -> RuntimeToolAvailability {
        if packaged_helper().is_some() {
            RuntimeToolAvailability::available()
        } else {
            RuntimeToolAvailability::unavailable(UNAVAILABLE)
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(&args, &["name", "revision"])?;
        let name = string(&args, "name", 255)?;
        let revision = string(&args, "revision", 64)?;
        let path = packaged_helper().ok_or_else(|| failure(UNAVAILABLE))?;
        let snapshot = authorized_html_snapshot(&self.0, &context, &name, Some(&revision)).await?;
        Ok(Box::new(Action {
            resources: vec![],
            details: None,
            approval: None,
            execute: Box::new(move || Box::pin(run(path, snapshot, context.cancel))),
        }))
    }
}

async fn run(path: PathBuf, snapshot: HtmlSnapshot, cancel: CancellationToken) -> Result<String> {
    check_cancel(&cancel)?;
    if !valid_html_name(&snapshot.name) || snapshot.source.len() > MAX_HTML_BYTES {
        return Err(failure("Invalid HTML snapshot."));
    }
    // Reject a replaced, unsigned, or differently entitled sibling before sending any draft.
    let mut image = Vec::new();
    const MAX_IMAGE: u64 = 4 * 1024 * 1024;
    tokio::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&path)
        .await
        .map_err(|_| failure(UNAVAILABLE))?
        .take(MAX_IMAGE + 1)
        .read_to_end(&mut image)
        .await
        .map_err(|_| failure(UNAVAILABLE))?;
    if image.len() as u64 > MAX_IMAGE
        || Some(revision(&image).as_str()) != option_env!("EXEC_HTML_INSPECT_SHA256")
    {
        return Err(failure(UNAVAILABLE));
    }
    let mut command = Command::new(path);
    command
        .env_clear()
        .current_dir("/")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    // Rust-created descriptors already use CLOEXEC. Cover inherited descriptors too;
    // preserve Rust's exec-error reporting descriptor until exec, not beyond it.
    #[cfg(target_os = "macos")]
    unsafe {
        command.pre_exec(|| {
            for fd in 3..libc::getdtablesize() {
                libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
            }
            Ok(())
        });
    }
    check_cancel(&cancel)?;
    let mut child = command.spawn().map_err(|_| failure(UNAVAILABLE))?;
    exchange(&mut child, snapshot, cancel, Duration::from_secs(12)).await
}

async fn exchange(
    child: &mut tokio::process::Child,
    snapshot: HtmlSnapshot,
    cancel: CancellationToken,
    deadline: Duration,
) -> Result<String> {
    let mut stdin = child.stdin.take().ok_or(Error::Internal)?;
    let stdout = child.stdout.take().ok_or(Error::Internal)?;
    let output = async {
        let send = async move {
            stdin.write_all(snapshot.name.as_bytes()).await?;
            stdin.write_all(&[0]).await?;
            stdin.write_all(snapshot.source.as_bytes()).await?;
            drop(stdin);
            Ok(())
        };
        let receive = async move {
            let mut data = vec![];
            stdout.take(MAX_RESULT + 1).read_to_end(&mut data).await?;
            if data.len() as u64 > MAX_RESULT {
                return Err(std::io::ErrorKind::InvalidData.into());
            }
            Ok(data)
        };
        let (_, data, status) =
            tokio::try_join!(send, receive, child.wait()).map_err(|_| failure(UNAVAILABLE))?;
        if !status.success() {
            return Err(failure(UNAVAILABLE));
        }
        validate_result(&data)
    };
    let result = tokio::select! { biased;
        _ = cancel.cancelled() => Err(Error::Cancelled),
        result = tokio::time::timeout(deadline, output) => result.unwrap_or_else(|_| Err(failure("Private WebKit inspection timed out."))),
    };
    if result.is_err() {
        let _ = child.start_kill();
        let _ = tokio::time::timeout(Duration::from_secs(1), child.wait()).await;
    }
    result
}

// Check the small helper protocol, not arbitrary JSON objects, markup, logs or image payloads.
#[derive(Deserialize, serde::Serialize)]
#[serde(
    tag = "status",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum Facts {
    NativeFallback,
    Sampled {
        text: String,
        text_truncated: bool,
        viewport_width: u32,
        viewport_height: u32,
        scroll_width: u32,
        scroll_height: u32,
        script_error_events: u32,
        csp_violation_events: u32,
    },
}
fn validate_result(data: &[u8]) -> Result<String> {
    let facts: Facts = serde_json::from_slice(data).map_err(|_| failure(UNAVAILABLE))?;
    if let Facts::Sampled { text, .. } = &facts
        && text.encode_utf16().count() > 1024
    {
        return Err(failure(UNAVAILABLE));
    }
    Ok(serde_json::to_string(&facts)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_bounded_facts_are_accepted() {
        let mut sample = serde_json::json!({"status":"sampled","text":"local result","textTruncated":false,"viewportWidth":640,"viewportHeight":360,"scrollWidth":850,"scrollHeight":360,"scriptErrorEvents":1,"cspViolationEvents":0});
        assert!(validate_result(sample.to_string().as_bytes()).is_ok());
        sample["text"] = "🙂".repeat(513).into();
        assert!(validate_result(sample.to_string().as_bytes()).is_err());
        sample["text"] = "".into();
        sample["source"] = "unrequested source".into();
        assert!(validate_result(sample.to_string().as_bytes()).is_err());
        assert!(validate_result(b"{}").is_err());
    }
    #[tokio::test]
    async fn cancellation_and_timeout_reap_unresponsive_children() {
        for interrupt in [false, true] {
            // Transport-only fixture that neither reads its input nor produces a result.
            let mut child = Command::new("/bin/sleep")
                .arg("30")
                .env_clear()
                .current_dir("/")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .kill_on_drop(true)
                .spawn()
                .unwrap();
            let cancel = CancellationToken::new();
            if interrupt {
                cancel.cancel();
            }
            let snapshot = HtmlSnapshot {
                name: "test.html".into(),
                source: "fixture".into(),
                revision: String::new(),
            };
            let error = exchange(&mut child, snapshot, cancel, Duration::from_millis(20))
                .await
                .unwrap_err();
            assert_eq!(error == Error::Cancelled, interrupt);
            assert!(child.try_wait().unwrap().is_some());
        }
    }
    #[test]
    fn cargo_test_is_not_a_packaged_backend() {
        assert!(packaged_helper().is_none());
    }
}
