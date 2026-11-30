use super::{workspace::Workspace, *};
use crate::check_cancel;
use crate::shell_logs::{LOG_LIMIT, ShellLogStore};
use serde_json::json;
use std::{process::Stdio, time::Duration};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
#[cfg(not(target_os = "macos"))]
use tokio::process::Command;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

#[cfg(target_os = "macos")]
mod macos;

struct ShellTool {
    logs: Option<Arc<ShellLogStore>>,
}
pub fn create_shell_tool() -> Arc<dyn Tool> {
    Arc::new(ShellTool { logs: None })
}
pub fn create_logged_shell_tool(logs: Arc<ShellLogStore>) -> Arc<dyn Tool> {
    Arc::new(ShellTool { logs: Some(logs) })
}
#[async_trait]
impl Tool for ShellTool {
    fn definition(&self) -> ToolDefinition {
        #[cfg(target_os = "macos")]
        let scope = macos::scope();
        #[cfg(not(target_os = "macos"))]
        let scope = "Starts in the selected workspace; not sandboxed.";
        let properties = json!({
            "command": {"type":"string","minLength":1},
            "description": {"type":"string","description":"Optional short human-readable action title, display metadata only; the exact command remains authoritative."},
            "timeout_seconds": {"type":"integer","minimum":1,"maximum":900}
        });
        #[cfg(target_os = "macos")]
        let properties = {
            let mut properties = properties;
            properties["file_ids"] = json!({
                "type":"array", "maxItems":4, "items":{"type":"string"},
                "description":"Optional IDs from conversation attachment metadata. Copies are readable at $TMPDIR/attachments/<id>/<name> for this call only."
            });
            properties
        };
        ToolDefinition {
            name: "shell".into(),
            description: format!(
                "Run approved Bash with bounded output. {scope} Timeout: 120s default, 900s max. Managed logs retain up to 64 MiB; inspect them instead of rerunning commands. Description is display-only. Process-group cleanup is best effort."
            ),
            parameters: schema(properties, &["command"]),
        }
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        #[cfg(target_os = "macos")]
        fields(
            &args,
            &["command", "timeout_seconds", "description", "file_ids"],
        )?;
        #[cfg(not(target_os = "macos"))]
        fields(&args, &["command", "timeout_seconds", "description"])?;
        #[cfg(target_os = "macos")]
        let attachments = macos::select_files(args.get("file_ids"), &context.available_files)?;
        let command = string(&args, "command", 32768)?;
        if command.trim().is_empty() {
            return Err(failure("Command must not be empty."));
        }
        let timeout = integer(&args, "timeout_seconds", 1, 900, Some(120))?;
        let log = self.logs.as_ref().map(|store| (store.clone(), new_id()));
        let resources = log
            .as_ref()
            .map(|(_, id)| {
                vec![ResourceRef {
                    id: id.clone(),
                    call_id: context.call_id.clone(),
                    kind: ResourceKind::ShellLog,
                }]
            })
            .unwrap_or_default();
        let workspace =
            blocking(move || Workspace::new(&context.workspace, context.cancel)).await?;
        let approval = format!(
            "Command:\n{command}\n\nDirectory: {}\nTimeout: {timeout} seconds",
            serde_json::to_string(&workspace.root.to_string_lossy()).unwrap()
        );
        Ok(Box::new(Action {
            resources,
            details: None,
            approval: Some(approval),
            execute: Box::new(move || {
                Box::pin(async move {
                    let workspace = blocking(move || {
                        workspace.path(".", false)?;
                        Ok(workspace)
                    })
                    .await?;
                    run(
                        command,
                        workspace.root,
                        timeout,
                        workspace.cancel,
                        log,
                        #[cfg(target_os = "macos")]
                        attachments,
                    )
                    .await
                })
            }),
        }))
    }
}
#[derive(Default)]
struct Capture {
    first: Vec<u8>,
    last: Vec<u8>,
    size: usize,
    log: Option<tokio::fs::File>,
    log_path: Option<std::path::PathBuf>,
    log_complete: bool,
    log_bytes: usize,
}
impl Capture {
    async fn append(&mut self, data: &[u8]) {
        if let Some(file) = &mut self.log {
            let retained = data.len().min(LOG_LIMIT.saturating_sub(self.log_bytes));
            if file.write_all(&data[..retained]).await.is_err() || retained < data.len() {
                self.log_complete = false;
                self.log = None;
            }
            self.log_bytes += retained;
        }
        self.size = self.size.saturating_add(data.len());
        self.first
            .extend_from_slice(&data[..data.len().min(15000 - self.first.len())]);
        self.last.extend_from_slice(data);
        if self.last.len() > 15000 {
            self.last.drain(..self.last.len() - 15000);
        }
    }
    fn text(&self) -> String {
        if self.size <= 30000 {
            let remainder = self.size - self.first.len();
            let mut all = self.first.clone();
            all.extend_from_slice(&self.last[self.last.len() - remainder..]);
            String::from_utf8_lossy(&all).into_owned()
        } else {
            format!(
                "{}\n[Output truncated: captured first/last 15,000 bytes of {} bytes.] {}\n{}",
                String::from_utf8_lossy(&self.first),
                self.size,
                match &self.log_path {
                    Some(path) => format!(
                        "{} captured output: {}. {} Do not rerun the original command.",
                        if self.log_complete {
                            "Full"
                        } else {
                            "Partial (retention limit or write/drain failure)"
                        },
                        path.display(),
                        if cfg!(target_os = "macos") {
                            "Use the authenticated log API; managed logs are private."
                        } else {
                            "Inspect this log with a separate approved command."
                        },
                    ),
                    None => "Full output was not retained.".into(),
                },
                String::from_utf8_lossy(&self.last)
            )
        }
    }
}
async fn drain(
    mut pipe: impl AsyncRead + Unpin,
    capture: Arc<Mutex<Capture>>,
) -> std::io::Result<()> {
    let mut data = [0; 8192];
    loop {
        let size = pipe.read(&mut data).await?;
        if size == 0 {
            return Ok(());
        }
        capture.lock().await.append(&data[..size]).await;
    }
}
fn kill_group(pid: u32, signal: i32) -> bool {
    // SAFETY: kill takes scalar values only; the negative child PID identifies
    // the process group created for this invocation, never the service's group.
    let result = unsafe { libc::kill(-(pid as i32), signal) };
    result == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}
async fn run(
    command: String,
    cwd: std::path::PathBuf,
    timeout: u64,
    cancel: CancellationToken,
    log: Option<(Arc<ShellLogStore>, String)>,
    #[cfg(target_os = "macos")] attachments: Vec<FileRef>,
) -> Result<String> {
    check_cancel(&cancel)?;
    let mut capture = Capture::default();
    if let Some((store, id)) = log {
        capture.log_path = Some(store.path(&id)?);
        capture.log = Some(store.writer(&id).await.map_err(|_| {
            failure("Could not create a retained shell log. The command did not start.")
        })?);
        capture.log_complete = true;
    }
    check_cancel(&cancel)?;
    #[cfg(target_os = "macos")]
    let scratch = blocking({
        let cancel = cancel.clone();
        move || {
            let scratch = macos::ScratchDir::new()?;
            scratch.stage(&attachments, &cancel)?;
            Ok(scratch)
        }
    })
    .await?;
    #[cfg(target_os = "macos")]
    let mut builder = {
        let state = capture
            .log_path
            .as_deref()
            .and_then(|path| path.parent())
            .map(|logs| {
                if logs.file_name().is_some_and(|name| name == "shell-logs") {
                    logs.parent()
                        .filter(|parent| parent.parent().is_some())
                        .unwrap_or(logs)
                } else {
                    logs
                }
            });
        macos::command(&cwd, &scratch, state, &command)?
    };
    #[cfg(not(target_os = "macos"))]
    let mut builder = {
        let mut builder = Command::new("/bin/bash");
        builder.args(["--noprofile", "--norc", "-c", &command]);
        builder
    };
    builder
        .current_dir(cwd)
        .env_clear()
        .env(
            "PATH",
            "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        )
        .env("LANG", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(target_os = "macos")]
    builder
        .env("HOME", scratch.path())
        .env("TMPDIR", scratch.path());
    #[cfg(not(target_os = "macos"))]
    builder
        .env("HOME", std::env::home_dir().unwrap_or_default())
        .env("TMPDIR", std::env::temp_dir());
    builder.process_group(0);
    // SAFETY: this child-only pre-exec hook calls only async-signal-safe POSIX
    // functions with initialized local storage. No allocation or locking occurs.
    unsafe {
        builder.pre_exec(|| {
            let mut set = std::mem::zeroed::<libc::sigset_t>();
            libc::sigemptyset(&mut set);
            if libc::sigprocmask(libc::SIG_SETMASK, &set, std::ptr::null_mut()) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    check_cancel(&cancel)?;
    let mut child = builder.spawn().map_err(|_| {
        failure(if cfg!(target_os = "macos") {
            "Could not launch the macOS shell sandbox. The command did not start."
        } else {
            "Could not start the shell command.\n(no output)"
        })
    })?;
    let pid = child.id().unwrap();
    let capture = Arc::new(Mutex::new(capture));
    let mut out = tokio::spawn(drain(child.stdout.take().unwrap(), capture.clone()));
    let mut err = tokio::spawn(drain(child.stderr.take().unwrap(), capture.clone()));
    let mut reason = None;
    let mut status = tokio::select! {
        biased;
        _=cancel.cancelled()=>{reason=Some("Command interrupted; it may have had effects.");None},
        _=tokio::time::sleep(Duration::from_secs(timeout))=>{reason=Some("Command timed out; it may have had effects.");None},
        status=child.wait()=>Some(status),
    };
    if status.is_none() {
        if !kill_group(pid, libc::SIGTERM) {
            reason = Some("Command cleanup failed; descendants may still be running.");
        }
        // Reap a cooperative parent during grace, but retain ownership until
        // escalation cleans descendants. macOS can report EPERM for a group
        // containing only the unreaped parent, rather than ESRCH.
        let grace = tokio::time::sleep(Duration::from_millis(250));
        tokio::pin!(grace);
        tokio::select! {exit=child.wait()=>{status=Some(exit);grace.await;},_=&mut grace=>{}}
    }
    if !kill_group(pid, libc::SIGKILL) {
        reason = Some("Command cleanup failed; descendants may still be running.");
    }
    let status = match status {
        Some(status) => status,
        None => child.wait().await,
    };
    let drained = tokio::time::timeout(Duration::from_secs(1), async {
        tokio::join!(&mut out, &mut err)
    })
    .await;
    if !matches!(&drained, Ok((Ok(Ok(())), Ok(Ok(()))))) {
        reason = Some("Command cleanup failed; descendants may still be running.");
        out.abort();
        err.abort();
    }
    #[cfg(target_os = "macos")]
    blocking(move || {
        drop(scratch);
        Ok(())
    })
    .await?;
    use std::os::unix::process::ExitStatusExt;
    let success = status.as_ref().is_ok_and(|s| s.success());
    let heading = if let Some(reason) = reason {
        reason.to_owned()
    } else if success {
        "Exit code: 0".into()
    } else {
        format!(
            "Command failed. Exit code: {}; signal: {}. It may have had effects.",
            status
                .as_ref()
                .ok()
                .and_then(|s| s.code())
                .map_or("none".into(), |s| s.to_string()),
            status
                .as_ref()
                .ok()
                .and_then(|s| s.signal())
                .map_or("none".into(), |s| s.to_string())
        )
    };
    let output = {
        let mut capture = capture.lock().await;
        if !matches!(&drained, Ok((Ok(Ok(())), Ok(Ok(()))))) {
            capture.log_complete = false;
        }
        if let Some(file) = &mut capture.log
            && file.sync_all().await.is_err()
        {
            capture.log_complete = false;
        }
        capture.text()
    };
    let result = format!(
        "{heading}\n{}",
        if output.is_empty() {
            "(no output)"
        } else {
            &output
        }
    );
    if reason.is_some() || !success {
        Err(failure(result))
    } else {
        Ok(result)
    }
}
