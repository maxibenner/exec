use super::*;
use crate::check_cancel;
use serde_json::json;
use std::{
    env, fs, io,
    os::unix::{
        fs::{FileExt, OpenOptionsExt},
        process::ExitStatusExt,
    },
    path::PathBuf,
    process::Stdio,
    time::Duration,
};
use tokio::process::Command;

mod groups;
use groups::ProcessGroup;

pub(crate) fn stop_session(id: &str) {
    groups::stop_session(id);
}

struct ShellTool;
pub fn create_shell_tool() -> Arc<dyn Tool> {
    Arc::new(ShellTool)
}

#[async_trait]
impl Tool for ShellTool {
    fn session_only_definition(&self) -> Option<ToolDefinition> {
        Some(self.definition())
    }

    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "shell".into(),
            description: "Run Bash with normal OS permissions, not sandboxed by Exec. Starts in $WORKSPACE if selected, otherwise $SESSION. Uses the user's $HOME and $TMPDIR. Returns an excerpt and the full log path. Runs until completion, Stop or an explicit timeout. Background jobs (command &) can continue until session deletion or backend shutdown.".into(),
            parameters: schema(json!({
                "command": {"type":"string","minLength":1},
                "description": {"type":"string","description":"Optional short action title for display only."},
                "timeout_seconds": {"type":"integer","minimum":1}
            }), &["command"]),
        }
    }

    async fn prepare(
        &self,
        mut args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(&args, &["command", "timeout_seconds", "description"])?;
        let Some(serde_json::Value::String(command)) = args.remove("command") else {
            return Err(failure("command must be a string."));
        };
        if command.trim().is_empty() || command.contains('\0') {
            return Err(failure(
                "command must be nonempty and contain no NUL bytes.",
            ));
        }
        let timeout = args
            .get("timeout_seconds")
            .filter(|value| !value.is_null())
            .map(|v| {
                v.as_u64()
                    .filter(|&n| n > 0)
                    .ok_or_else(|| failure("timeout_seconds must be a positive integer."))
            })
            .transpose()?;
        let approval = format!(
            "Command:\n{command}\n\nDirectory: {}\nTimeout: {}",
            serde_json::to_string(&context.cwd().to_string_lossy()).unwrap(),
            timeout.map_or_else(|| "none".into(), |n| format!("{n} seconds"))
        );
        Ok(Box::new(Action {
            resources: vec![],
            details: None,
            approval: Some(approval),
            execute: Box::new(move || Box::pin(run(command, context, timeout))),
        }))
    }
}

fn configure_environment(builder: &mut Command, context: &ToolContext) -> Result<()> {
    let home = env::home_dir().unwrap_or_default();
    let mut paths = Vec::new();
    for path in env::split_paths(&env::var_os("PATH").unwrap_or_default())
        .chain([home.join(".cargo/bin"), home.join(".local/bin")])
        .chain(env::split_paths("/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"))
    {
        if path.is_absolute() && !paths.contains(&path) {
            paths.push(path);
        }
    }
    // Do not forward service credentials, startup hooks, or exported shell functions.
    builder
        .env_clear()
        .env(
            "PATH",
            env::join_paths(paths).map_err(|e| failure(format!("Build shell PATH: {e}")))?,
        )
        .env("HOME", home)
        .env("TMPDIR", env::temp_dir())
        .env("SESSION", &context.session_dir)
        .env(
            "LANG",
            if cfg!(target_os = "macos") {
                "en_US.UTF-8"
            } else {
                "C.UTF-8"
            },
        );
    if !context.workspace.is_empty() {
        builder.env("WORKSPACE", &context.workspace);
    }
    for key in [
        "LANG",
        "LANGUAGE",
        "LC_ALL",
        "LC_CTYPE",
        "LC_COLLATE",
        "LC_MESSAGES",
        "LC_MONETARY",
        "LC_NUMERIC",
        "LC_TIME",
    ] {
        if let Some(value) = env::var_os(key).filter(|v| !v.is_empty()) {
            builder.env(key, value);
        }
    }
    Ok(())
}

// Both descriptors share an append-only offset. A background job can keep writing
// after Bash exits; reading a snapshot must neither seek its fd nor wait for EOF.
fn open_log(path: PathBuf) -> Result<fs::File> {
    let open = || -> io::Result<fs::File> {
        let dir = path.parent().unwrap();
        fs::create_dir_all(dir)?;
        if !dir.symlink_metadata()?.is_dir() {
            return Err(io::Error::other("Expected a session directory, not a link"));
        }
        fs::OpenOptions::new()
            .read(true)
            .append(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
    };
    open().map_err(|e| failure(format!("Create shell log {}: {e}", path.display())))
}

fn excerpt(file: &fs::File) -> io::Result<String> {
    const EDGE: usize = 15_000;
    let size = file.metadata()?.len();
    let read = |offset, len| -> io::Result<String> {
        let mut bytes = vec![0; len];
        file.read_exact_at(&mut bytes, offset)?;
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    };
    if size == 0 {
        return Ok("(no output)".into());
    }
    // Lossy conversion of binary output can expand a single byte to three.
    if size <= 2 * EDGE as u64 {
        let text = read(0, size as usize)?;
        if text.len() <= 2 * EDGE {
            return Ok(text);
        }
    }
    let edge = size.min(EDGE as u64);
    let first = read(0, edge as usize)?;
    let last = read(size - edge, edge as usize)?;
    Ok(format!(
        "{}\n[Output truncated: {size} bytes in log.]\n{}",
        &first[..first.floor_char_boundary(EDGE)],
        &last[last.ceil_char_boundary(last.len().saturating_sub(EDGE))..]
    ))
}

async fn run(command: String, context: ToolContext, timeout: Option<u64>) -> Result<String> {
    check_cancel(&context.cancel)?;
    let path = context.resolve_path(&format!("$SESSION/logs/{}.log", new_id()), true)?;
    let name = context.portable_path(&path);
    let log = blocking(move || open_log(path)).await?;
    let output = || {
        log.try_clone()
            .map_err(|e| failure(format!("Attach shell log {name}: {e}")))
    };
    let mut builder = Command::new("/bin/bash");
    configure_environment(&mut builder, &context)?;
    builder
        .args(["--noprofile", "--norc", "-c", &command])
        .current_dir(context.cwd())
        .stdin(Stdio::null())
        .stdout(output()?)
        .stderr(output()?)
        .kill_on_drop(true)
        .process_group(0);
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
    check_cancel(&context.cancel)?;
    let mut child = builder.spawn().map_err(|e| {
        failure(format!(
            "Start Bash in {}: {e}\nLog: {name}",
            context.cwd().display()
        ))
    })?;
    let group = ProcessGroup::new(context.conversation_id, child.id().unwrap());
    let deadline = async {
        match timeout {
            Some(seconds) => tokio::time::sleep(Duration::from_secs(seconds)).await,
            None => std::future::pending().await,
        }
    };
    let mut reason = None;
    let status = tokio::select! {
        biased;
        _ = context.cancel.cancelled() => {reason = Some("Command interrupted; it may have had effects."); None},
        _ = deadline => {reason = Some("Command timed out; it may have had effects."); None},
        status = child.wait() => Some(status),
    };
    let status = match status {
        Some(status) => status,
        None => group.terminate(&mut child).await,
    };
    let success = reason.is_none() && status.as_ref().is_ok_and(|s| s.success());
    if success {
        group.keep_background();
    } else {
        drop(group);
    }
    let mut heading = match status {
        Ok(status) => match status.code() {
            Some(code) => format!("Exit code: {code}"),
            None => format!(
                "Terminated by signal: {}",
                status.signal().unwrap_or_default()
            ),
        },
        Err(error) => format!("Wait for Bash: {error}"),
    };
    if let Some(reason) = reason {
        heading = format!("{reason}\n{heading}");
    }
    let output = blocking(move || Ok(excerpt(&log)))
        .await?
        .unwrap_or_else(|e| format!("Read log excerpt: {e}"));
    let result = format!("{heading}\nLog: {name}\n{output}");
    if success {
        Ok(result)
    } else {
        Err(failure(result))
    }
}

#[cfg(test)]
mod tests;
