use super::*;
use std::os::unix::fs::PermissionsExt;

fn context(dir: &std::path::Path) -> ToolContext {
    let mut context = ToolContext::idle(new_id(), "fake".into(), None, String::new(), None);
    context.session_dir = dir.to_owned();
    context.shell_enabled = true;
    context
}

#[tokio::test]
async fn background_output_survives_the_call_and_cleanup_is_session_scoped() {
    let dir = tempfile::tempdir().unwrap();
    let ctx = context(dir.path());
    let command = r#"(trap '' TERM; while [ ! -f go ] && [ $SECONDS -lt 6 ]; do sleep 0.02; done; printf running; exec sleep 30) & echo $! > pid"#;
    let result = run(command.into(), ctx.clone(), Some(3)).await.unwrap();
    let path = result
        .lines()
        .find_map(|s| s.strip_prefix("Log: "))
        .unwrap();
    let log = ctx.resolve_path(path, false).unwrap();
    stop_session(&new_id());
    run("touch go".into(), ctx.clone(), None).await.unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        while fs::read(&log).unwrap() != b"running" {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    stop_session(&ctx.conversation_id);
    let pid = fs::read_to_string(dir.path().join("pid")).unwrap();
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            let state = Command::new("/bin/ps")
                .args(["-o", "stat=", "-p", pid.trim()])
                .output()
                .await
                .unwrap();
            let status = std::str::from_utf8(&state.stdout).unwrap().trim();
            if status.is_empty() || status.starts_with('Z') {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn development_path_and_locale_but_not_startup_hooks_or_credentials() {
    // Set the environment in a subprocess so concurrent tests are unaffected.
    let Some(dir) = env::var_os("EXEC_SHELL_FIXTURE") else {
        let dir = tempfile::tempdir().unwrap();
        let tool = dir.path().join("my-dev-tool");
        fs::write(&tool, "#!/bin/sh\nprintf dev-tool").unwrap();
        fs::set_permissions(&tool, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(dir.path().join("startup"), "exit 42").unwrap();
        let status = Command::new(env::current_exe().unwrap())
            .args(["--exact", "tools::shell::tests::development_path_and_locale_but_not_startup_hooks_or_credentials"])
            .env("EXEC_SHELL_FIXTURE", dir.path())
            .env("PATH", format!(":.:relative:{}", dir.path().display()))
            .env("BASH_ENV", dir.path().join("startup"))
            .env("EXEC_FAKE_SECRET", "synthetic")
            .env("LANG", "en_US.UTF-8")
            .env("LC_TIME", "C")
            .status().await.unwrap();
        assert!(status.success());
        return;
    };
    let command = format!(
        r#"# {}
        set -e
        test "$LANG" = en_US.UTF-8; test "$LC_TIME" = C
        test -z "${{EXEC_FAKE_SECRET+x}}"
        case ":$PATH:" in *::*|*:.:*|*:relative:*) exit 12;; esac
        my-dev-tool"#,
        "x".repeat(50000)
    );
    let action = create_shell_tool()
        .prepare(
            json!({"command": command, "timeout_seconds": 3600})
                .as_object()
                .unwrap()
                .clone(),
            context(std::path::Path::new(&dir)),
        )
        .await
        .unwrap();
    assert!(action.approval().unwrap().contains("Timeout: 3600 seconds"));
    assert!(action.execute().await.unwrap().ends_with("dev-tool"));
}
