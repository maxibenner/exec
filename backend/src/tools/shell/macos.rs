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
// The policy and model-facing description use the same allowlist. These are
// installed runtimes, not package-manager caches, state, or user configuration.
const READ_ONLY_DIRS: &[&str] = &[
    "/bin",
    "/sbin",
    "/usr/bin",
    "/usr/sbin",
    "/usr/lib",
    "/usr/libexec",
    "/usr/share",
    "/System/Library",
    "/System/Volumes/Preboot/Cryptexes/OS",
    "/Library/Developer/CommandLineTools",
    "/Applications/Xcode.app/Contents/Developer",
    "/opt/homebrew/bin",
    "/opt/homebrew/lib",
    "/opt/homebrew/Cellar",
    "/opt/homebrew/opt",
    "/usr/local/bin",
    "/usr/local/lib",
    "/usr/local/Cellar",
    "/usr/local/opt",
];

pub(super) fn scope() -> String {
    format!(
        "macOS Seatbelt: read and write the selected workspace (initial working directory) and private scratch ($TMPDIR and $HOME, fresh each call). Store files needed by later calls in the workspace. Read-only runtime directories, when present: {}. Do not access other data directories. Network access is enabled.",
        READ_ONLY_DIRS.join(", ")
    )
}

fn policy() -> String {
    let mut profile = PROFILE.to_owned();
    profile.push_str("\n(allow file-read* file-test-existence file-map-executable process-exec\n");
    for root in READ_ONLY_DIRS {
        profile.push_str(&format!("    (subpath \"{root}\")\n"));
    }
    profile.push(')');
    profile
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

pub(super) fn command(workspace: &Path, scratch: &ScratchDir, script: &str) -> Result<Command> {
    if !workspace.is_absolute() || workspace.parent().is_none() {
        return Err(failure(
            "The macOS shell needs a workspace below the filesystem root. The command did not start.",
        ));
    }
    Ok(with_profile(&policy(), workspace, scratch.path(), script))
}

fn with_profile(profile: &str, workspace: &Path, scratch: &Path, script: &str) -> Command {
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
        .args(["--", "/bin/bash", "--noprofile", "--norc", "-c", script]);
    builder
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn invalid_policy_never_executes_the_script() {
        let root = tempfile::tempdir().unwrap();
        let output = with_profile(
            "(version 1)(invalid-rule)",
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
