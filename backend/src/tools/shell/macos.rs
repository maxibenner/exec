use super::{failure, new_id, workspace::revision};
use crate::{
    Result, check_cancel,
    core::{FileRef, shell_attachment_path, validate_message_files},
};
use serde_json::Value;
use std::{
    ffi::OsString,
    fs,
    io::Read,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
};
use tokio::process::Command;
use tokio_util::sync::CancellationToken;

const PROFILE: &str = include_str!("seatbelt.sb");
pub(super) fn scope() -> &'static str {
    "macOS Seatbelt: write only in the selected workspace and private scratch ($TMPDIR and $HOME, fresh each call). Ordinary files outside those directories may be read and executed; common credential and private-data paths are blocked. Do not access unrelated private data. Store files needed by later calls in the workspace."
}

fn account_home() -> Result<PathBuf> {
    use std::{
        ffi::{CStr, OsStr},
        os::unix::ffi::OsStrExt,
    };
    let unavailable =
        || failure("Could not resolve the macOS account home. The command did not start.");
    let mut record = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut result = std::ptr::null_mut();
    let mut buffer = vec![0; 16 * 1024];
    // SAFETY: record and buffer are writable, and on success pw_dir is a
    // NUL-terminated string valid until the buffer is dropped.
    let home = unsafe {
        if libc::getpwuid_r(
            libc::geteuid(),
            record.as_mut_ptr(),
            buffer.as_mut_ptr(),
            buffer.len(),
            &mut result,
        ) != 0
            || result.is_null()
            || (*result).pw_dir.is_null()
        {
            return Err(unavailable());
        }
        PathBuf::from(OsStr::from_bytes(
            CStr::from_ptr((*result).pw_dir).to_bytes(),
        ))
    };
    if !home.is_absolute() || home.parent().is_none() {
        return Err(unavailable());
    }
    home.canonicalize()
        .map_err(|_| unavailable())
        .and_then(|home| {
            if home.parent().is_some() {
                Ok(home)
            } else {
                Err(unavailable())
            }
        })
}

pub(super) fn select_files(value: Option<&Value>, available: &[FileRef]) -> Result<Vec<FileRef>> {
    let Some(value) = value else {
        return Ok(vec![]);
    };
    let invalid = || failure("Use up to four file_ids from the attachments in this conversation.");
    let ids = value
        .as_array()
        .filter(|ids| ids.len() <= 4)
        .ok_or_else(invalid)?;
    let files = ids
        .iter()
        .map(|id| {
            let id = id.as_str().ok_or_else(invalid)?;
            available
                .iter()
                .find(|file| file.id == id)
                .cloned()
                .ok_or_else(invalid)
        })
        .collect::<Result<Vec<_>>>()?;
    validate_message_files(&files)?;
    Ok(files)
}

pub(super) struct ScratchDir(PathBuf);
impl ScratchDir {
    pub(super) fn new() -> Result<Self> {
        let failed =
            |_| failure("Could not create private shell scratch space. The command did not start.");
        let parent = std::env::temp_dir().canonicalize().map_err(failed)?;
        let path = parent.join(format!("exec-shell-{}", new_id()));
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&path)
            .map_err(failed)?;
        Ok(Self(path))
    }

    pub(super) fn stage(&self, files: &[FileRef], cancel: &CancellationToken) -> Result<()> {
        let failed = || {
            failure("An attached file could not be staged or changed. The command did not start.")
        };
        for reference in files {
            check_cancel(cancel)?;
            // The runner selects references from consumed user messages, not from command
            // text. Copy verified bytes, never link the private original into writable scratch.
            let file = fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(&reference.path)
                .map_err(|_| failed())?;
            let meta = file.metadata().map_err(|_| failed())?;
            if !meta.is_file() || meta.len() != reference.byte_count as u64 {
                return Err(failed());
            }
            let mut bytes = Vec::with_capacity(reference.byte_count);
            file.take(reference.byte_count as u64 + 1)
                .read_to_end(&mut bytes)
                .map_err(|_| failed())?;
            if bytes.len() != reference.byte_count
                || !revision(&bytes).eq_ignore_ascii_case(&reference.sha256)
            {
                return Err(failed());
            }
            let path = self.0.join(shell_attachment_path(reference));
            fs::create_dir_all(path.parent().unwrap()).map_err(|_| failed())?;
            fs::write(path, bytes).map_err(|_| failed())?;
        }
        Ok(())
    }

    pub(super) fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for ScratchDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub(super) fn command(
    workspace: &Path,
    scratch: &ScratchDir,
    state: Option<&Path>,
    script: &str,
) -> Result<Command> {
    if !workspace.is_absolute() || workspace.parent().is_none() {
        return Err(failure(
            "The macOS shell needs a workspace below the filesystem root. The command did not start.",
        ));
    }
    let protected_state = state
        .map(Path::to_path_buf)
        .unwrap_or_else(|| scratch.path().join(".exec-protected-state"));
    Ok(with_profile(
        PROFILE,
        workspace,
        scratch.path(),
        &account_home()?,
        &protected_state,
        script,
    ))
}

fn with_profile(
    profile: &str,
    workspace: &Path,
    scratch: &Path,
    home: &Path,
    protected_state: &Path,
    script: &str,
) -> Command {
    let parameter = |name, path: &Path| {
        let mut value = OsString::from(name);
        value.push(path);
        value
    };
    // The system launcher applies the profile before executing Bash. A spawn
    // or policy error must never recover by launching Bash directly.
    let mut builder = Command::new("/usr/bin/sandbox-exec");
    builder
        .args(["-p", profile, "-D"])
        .arg(parameter("WORKSPACE=", workspace))
        .arg("-D")
        .arg(parameter("SCRATCH=", scratch))
        .arg("-D")
        .arg(parameter("ACCOUNT_HOME=", home))
        .arg("-D")
        .arg(parameter("PROTECTED_STATE=", protected_state))
        .args(["--", "/bin/bash", "--noprofile", "--norc", "-c", script]);
    builder
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn account_and_service_data_stay_private_even_inside_workspace() {
        let root = tempfile::tempdir().unwrap();
        let workspace = root.path().canonicalize().unwrap();
        let home = workspace.join("account");
        let state = workspace.join("state");
        let scratch = workspace.join("exec-shell-0001");
        for relative in [
            "account/.ssh",
            "state",
            "exec-shell-0001",
            "exec-shell-0002",
        ] {
            let path = workspace.join(relative);
            fs::create_dir_all(&path).unwrap();
            fs::write(path.join("fixture"), "synthetic data").unwrap();
        }
        fs::write(home.join("ordinary"), "allowed").unwrap();
        let output = with_profile(
            PROFILE,
            &workspace,
            &scratch,
            &home,
            &state,
            r#"
                set -e
                test "$(/bin/cat account/ordinary)" = allowed
                test "$(/bin/cat exec-shell-0001/fixture)" = 'synthetic data'
                for path in account/.ssh/fixture state/fixture exec-shell-0002/fixture; do
                    if /bin/cat "$path" >/dev/null 2>&1; then exit 31; fi
                    if (printf no > "$path") 2>/dev/null; then exit 32; fi
                done
            "#,
        )
        .current_dir(&workspace)
        .env_clear()
        .output()
        .await
        .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }

    #[tokio::test]
    async fn invalid_policy_never_executes_the_script() {
        let root = tempfile::tempdir().unwrap();
        let output = with_profile(
            "(version 1)(invalid-rule)",
            root.path(),
            root.path(),
            root.path(),
            root.path(),
            "printf started > must-not-exist",
        )
        .current_dir(root.path())
        .env_clear()
        .output()
        .await
        .unwrap();
        assert!(!output.status.success());
        assert!(!root.path().join("must-not-exist").exists());
    }
}
