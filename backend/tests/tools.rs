mod support;
use exec_agent::{Result, core::*, tools::create_workspace_tools};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use support::*;
use tokio_util::sync::CancellationToken;
async fn prepare(
    root: &std::path::Path,
    name: &str,
    args: Value,
    cancel: CancellationToken,
) -> Result<Box<dyn PreparedTool>> {
    create_workspace_tools()
        .into_iter()
        .find(|t| t.definition().name == name)
        .unwrap()
        .prepare(
            args.as_object().unwrap().clone(),
            ToolContext {
                available_images: vec![],
                available_files: vec![],
                session_dir: root.canonicalize().unwrap(),
                shell_enabled: false,
                conversation_id: new_id(),
                capture_preview: None,
                operation_id: new_id(),
                search_model: None,
                call_id: "test-call".into(),
                model: "fake".into(),
                workspace: root.to_string_lossy().into(),
                cancel,
            },
        )
        .await
}
async fn execute(root: &std::path::Path, name: &str, args: Value) -> Result<String> {
    prepare(root, name, args, CancellationToken::new())
        .await?
        .execute()
        .await
}
fn edit(path: &str, before: &str, after: &str) -> Value {
    json!({"path":path,"old_text":before,"new_text":after})
}
fn tool_call(name: &str, args: Value) -> ProviderEvent {
    ProviderEvent::ToolCall(ToolCall {
        id: "call".into(),
        name: name.into(),
        arguments: args.as_object().unwrap().clone(),
    })
}
fn runtime(root: &std::path::Path, p: Arc<dyn ChatProvider>) -> Arc<Conversation> {
    let mut config = options(p, create_workspace_tools());
    config.workspace = root.to_string_lossy().into();
    let c = Conversation::new(config, None).unwrap();
    c.attach_session(root.canonicalize().unwrap());
    c
}
#[tokio::test]
async fn file_read_pages_reconstruct_long_lines_and_ignore_invalid_suffixes() {
    let root = directory();
    let text = format!("{}\nlast line\n", "λ🦀".repeat(15_000));
    let path = root.path().join("text");
    fs::write(&path, &text).unwrap();
    let mut args = json!({"path":"text","start_line":1,"end_line":2});
    let mut restored = String::new();
    loop {
        let out = execute(root.path(), "read_file", args).await.unwrap();
        let (header, bytes) = out.split_once('\n').unwrap();
        assert!(out.len() <= 32768 && !bytes.is_empty());
        restored.push_str(bytes);
        assert!(header.contains(&format!("next_offset: {};", restored.len())));
        if header.contains("eof: true") {
            break;
        }
        args = json!({"path":"text","offset":restored.len()});
    }
    assert_eq!(restored, text);
    fs::write(path, b"first\n\xff\0").unwrap();
    let out = execute(
        root.path(),
        "read_file",
        json!({"path":"text","start_line":1,"end_line":1}),
    )
    .await
    .unwrap();
    assert!(out.contains("eof: false") && out.ends_with("\nfirst\n"));
    let bytes = execute(root.path(), "read_file", json!({"path":"text","offset":6}))
        .await
        .unwrap();
    assert!(bytes.contains("encoding: base64") && bytes.ends_with("/wA="));
}
#[tokio::test]
async fn file_read_seeks_past_100_mib_and_allows_ranges_over_400_lines() {
    use std::os::unix::fs::FileExt;
    let root = directory();
    let file = fs::File::create(root.path().join("log")).unwrap();
    let offset = 100 * 1024 * 1024;
    file.write_all_at("line\n".repeat(600).as_bytes(), 0)
        .unwrap();
    file.write_all_at(b"middle-end", offset).unwrap();
    let bytes = execute(
        root.path(),
        "read_file",
        json!({"path":"log","offset":offset,"length":6}),
    )
    .await
    .unwrap();
    assert!(bytes.ends_with("\nmiddle") && bytes.contains("eof: false"));
    let prefix = execute(
        root.path(),
        "read_file",
        json!({"path":"log","start_line":2,"end_line":600}),
    )
    .await
    .unwrap();
    assert_eq!(prefix.matches("line\n").count(), 599);
}
#[tokio::test]
async fn file_search_and_edit_span_chunks_in_large_files_without_hash_arguments() {
    let root = directory();
    let before = format!(
        "{}\n{}needle🦀\nend",
        "q".repeat(17 * 65536 - 1),
        "x".repeat(65534)
    );
    let path = root.path().join("log");
    fs::write(&path, &before).unwrap();
    let result = execute(
        root.path(),
        "search_text",
        json!({"path":"log","query":"needle🦀"}),
    )
    .await
    .unwrap();
    assert!(result.contains("\"log\":2:") && result.contains("needle🦀 [byte"));
    let insert = "\"".repeat(100_000);
    execute(root.path(), "edit_file", edit("log", "needle🦀", &insert))
        .await
        .unwrap();
    assert_eq!(
        fs::read_to_string(path).unwrap(),
        before.replace("needle🦀", &insert)
    );
}
#[tokio::test]
async fn file_pages_cover_wide_and_deep_trees_and_more_than_100_matches() {
    let root = directory();
    for i in (0..2050).rev() {
        fs::write(root.path().join(format!("item-{i:04}")), b"").unwrap();
    }
    let deepest = root.path().join("z/".repeat(20));
    fs::create_dir_all(&deepest).unwrap();
    fs::write(deepest.join("results"), "unique needle\n".repeat(800)).unwrap();
    let mut listed = Vec::new();
    let mut args = json!({"path":"."});
    loop {
        let page = execute(root.path(), "list_files", args).await.unwrap();
        listed.extend(
            page.lines()
                .filter(|s| s.starts_with("\"item-"))
                .map(str::to_owned),
        );
        let Some((_, cursor)) = page.split_once("next_cursor: ") else {
            assert!(page.ends_with("end: true"));
            break;
        };
        args = json!({"path":".","cursor":cursor});
    }
    assert_eq!(
        listed,
        (0..2050)
            .map(|i| format!("\"item-{i:04}\""))
            .collect::<Vec<_>>()
    );
    let mut cursor = 0;
    loop {
        let out = execute(
            root.path(),
            "search_text",
            json!({"path":".","query":"needle","cursor":cursor}),
        )
        .await
        .unwrap();
        assert!(
            out.len() <= 32768 && out.contains(&format!("results\":{}: unique needle", cursor + 1))
        );
        cursor += out.matches("unique needle").count();
        if out.ends_with("end: true") {
            break;
        }
        assert!(out.ends_with(&format!("next_cursor: {cursor}")));
    }
    assert_eq!(cursor, 800);
}
#[tokio::test]
async fn file_tools_reject_traversal_and_symlinks_without_shell() {
    let root = directory();
    let outside = directory();
    fs::write(outside.path().join("secret"), "outside").unwrap();
    symlink(outside.path(), root.path().join("linked")).unwrap();
    symlink(outside.path().join("secret"), root.path().join("file-link")).unwrap();
    for path in [
        "../secret".into(),
        outside.path().join("secret").to_string_lossy().into_owned(),
        "linked/secret".into(),
        "file-link".into(),
    ] {
        assert!(
            execute(
                root.path(),
                "read_file",
                json!({"path":path,"start_line":1,"end_line":10})
            )
            .await
            .is_err(),
            "{path}"
        );
    }
    assert!(
        execute(root.path(), "list_files", json!({"path":"."}))
            .await
            .unwrap()
            .contains("symlink; not followed")
    );
    assert!(
        execute(root.path(), "list_files", json!({"path":"linked"}))
            .await
            .is_err()
    );
}
#[tokio::test]
async fn search_literal_includes_hidden_and_build_files_and_reports_skips() {
    let root = directory();
    for dir in ["src", "node_modules", "dist"] {
        fs::create_dir(root.path().join(dir)).unwrap();
    }
    fs::write(root.path().join("src/main.txt"), "needle.*\nNEEDLE.*\n").unwrap();
    fs::write(root.path().join(".hidden"), "needle.* hidden").unwrap();
    fs::write(root.path().join("node_modules/dep"), "needle.* dependency").unwrap();
    fs::write(root.path().join("dist/build"), "needle.* build").unwrap();
    symlink(root.path().join("src"), root.path().join("linked")).unwrap();
    let out = execute(
        root.path(),
        "search_text",
        json!({"path":".","query":"needle.*"}),
    )
    .await
    .unwrap();
    assert!(out.contains("src/main.txt\":1: needle.*"));
    assert!(out.contains("dependency") && out.contains("build") && out.contains("hidden"));
    assert!(!out.contains(":2:") && out.contains("symlink; not followed"));
    assert!(
        execute(root.path(), "search_text", json!({"path":".","query":""}))
            .await
            .is_err()
    );
}
#[tokio::test]
async fn edit_prepares_without_writing_applies_exact_text_preserves_mode() {
    let root = directory();
    let path = root.path().join("script");
    let before = "\u{feff}first\nsecond\n";
    fs::write(&path, before).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o750)).unwrap();
    let p = prepare(
        root.path(),
        "edit_file",
        edit("script", "second", "changed"),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(p.approval().unwrap().contains("-second\n+changed\n"));
    assert!(p.resources().is_empty());
    assert_eq!(fs::read_to_string(&path).unwrap(), before);
    assert!(p.execute().await.unwrap().contains("Edited"));
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        "\u{feff}first\nchanged\n"
    );
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o750
    );
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
}
#[tokio::test]
async fn stale_nonunique_edits_leave_target_and_no_staging_files() {
    let root = directory();
    let path = root.path().join("file");
    fs::write(&path, "aaa").unwrap();
    assert!(
        prepare(
            root.path(),
            "edit_file",
            edit("file", "aa", "b"),
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    assert!(
        prepare(
            root.path(),
            "edit_file",
            edit("file", "wrong", "new"),
            CancellationToken::new()
        )
        .await
        .is_err()
    );
    let p = prepare(
        root.path(),
        "edit_file",
        edit("file", "aaa", "approved"),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    fs::write(&path, "external change").unwrap();
    assert!(
        p.execute()
            .await
            .unwrap_err()
            .to_string()
            .contains("changed while approval")
    );
    assert_eq!(fs::read_to_string(path).unwrap(), "external change");
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
}
#[tokio::test]
async fn concurrent_edits_serialize_checks_so_only_one_revision_wins() {
    let root = directory();
    fs::write(root.path().join("file"), "original").unwrap();
    let a = prepare(
        root.path(),
        "edit_file",
        edit("file", "original", "first"),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let b = prepare(
        root.path(),
        "edit_file",
        edit("file", "original", "second"),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    let (a, b) = tokio::join!(a.execute(), b.execute());
    assert_ne!(a.is_ok(), b.is_ok());
    assert!(matches!(
        fs::read_to_string(root.path().join("file"))
            .unwrap()
            .as_str(),
        "first" | "second"
    ));
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
}
#[tokio::test]
async fn creation_never_overwrites_competitor_and_cancellation_never_writes() {
    let root = directory();
    let args = json!({"path":"new","old_text":"","new_text":"new content"});
    let p = prepare(
        root.path(),
        "edit_file",
        args.clone(),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    fs::write(root.path().join("new"), "competitor").unwrap();
    assert!(
        p.execute()
            .await
            .unwrap_err()
            .to_string()
            .contains("no longer available")
    );
    assert_eq!(
        fs::read_to_string(root.path().join("new")).unwrap(),
        "competitor"
    );
    let cancel = CancellationToken::new();
    let mut args = args;
    args["path"] = json!("cancelled");
    let p = prepare(root.path(), "edit_file", args.clone(), cancel.clone())
        .await
        .unwrap();
    cancel.cancel();
    assert!(p.execute().await.is_err());
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
    args["path"] = json!("created");
    execute(root.path(), "edit_file", args).await.unwrap();
    assert_eq!(
        fs::read_to_string(root.path().join("created")).unwrap(),
        "new content"
    );
}
#[tokio::test]
async fn ancestor_replaced_with_symlink_during_approval_is_refused() {
    let root = directory();
    let outside = directory();
    fs::create_dir(root.path().join("nested")).unwrap();
    fs::write(root.path().join("nested/file"), "original").unwrap();
    fs::write(outside.path().join("file"), "outside").unwrap();
    let p = prepare(
        root.path(),
        "edit_file",
        edit("nested/file", "original", "new"),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    fs::remove_dir_all(root.path().join("nested")).unwrap();
    symlink(outside.path(), root.path().join("nested")).unwrap();
    assert!(p.execute().await.is_err());
    assert_eq!(
        fs::read_to_string(outside.path().join("file")).unwrap(),
        "outside"
    );
}
#[tokio::test]
async fn stale_approved_edit_becomes_actionable_tool_failure_without_effects() {
    let root = directory();
    fs::write(root.path().join("file"), "original").unwrap();
    let p = FakeProvider::new(vec![
        response(vec![
            tool_call("edit_file", edit("file", "original", "new")),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let c = runtime(root.path(), p);
    let run = c.submit("Edit".into()).unwrap();
    let a = approval(&c).await;
    fs::write(root.path().join("file"), "external change").unwrap();
    c.resolve_approval(&run.operation_id, &a.id, true);
    complete(run).await;
    assert_eq!(outcomes(&c), [ToolOutcome::Failed]);
    assert!(
        c.snapshot().messages[2]
            .text()
            .contains("changed while approval")
    );
    assert_eq!(
        fs::read_to_string(root.path().join("file")).unwrap(),
        "external change"
    );
}
#[tokio::test]
async fn shell_requires_approval_uses_workspace_combines_output_and_reports_failure() {
    let root = directory();
    let p = prepare(
        root.path(),
        "shell",
        json!({"command":"pwd; printf out; printf err >&2","timeout_seconds":3}),
        CancellationToken::new(),
    )
    .await
    .unwrap();
    assert!(p.approval().unwrap().contains("Timeout: 3 seconds"));
    assert!(p.approval().unwrap().contains("pwd;"));
    let out = p.execute().await.unwrap();
    for text in [
        "Exit code: 0",
        "out",
        "err",
        &fs::canonicalize(root.path()).unwrap().to_string_lossy(),
    ] {
        assert!(out.contains(text));
    }
    let error = execute(
        root.path(),
        "shell",
        json!({"command":"printf 'failed output'; exit 7"}),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(error.contains("Exit code: 7") && error.contains("failed output"));
}
#[cfg(target_os = "macos")]
#[tokio::test]
async fn macos_shell_uses_normal_home_and_temp_and_can_write_siblings() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().join("workspace = \"fixture\"");
    fs::create_dir(&workspace).unwrap();
    let outside = root.path().join("outside");
    fs::write(&outside, "fixture").unwrap();
    let program = root.path().join("outside-tool");
    fs::write(&program, "#!/bin/sh\nprintf executable\n").unwrap();
    fs::set_permissions(program, fs::Permissions::from_mode(0o700)).unwrap();

    let output = execute(
        &workspace,
        "shell",
        json!({"command": r#"
            set -e
            printf inside > result
            test "$(/bin/cat ../outside)" = fixture
            test "$(../outside-tool)" = executable
            /bin/bash -c 'printf updated > ../outside'
            printf '%s' "$HOME" > home-path
            printf '%s' "$TMPDIR" > temp-path
        "#}),
    )
    .await
    .unwrap();
    assert!(output.starts_with("Exit code: 0"));
    assert_eq!(fs::read_to_string(&outside).unwrap(), "updated");
    assert_eq!(fs::read(workspace.join("result")).unwrap(), b"inside");
    assert_eq!(
        fs::read(workspace.join("home-path")).unwrap(),
        std::env::home_dir()
            .unwrap_or_default()
            .as_os_str()
            .as_encoded_bytes(),
    );
    assert_eq!(
        fs::read(workspace.join("temp-path")).unwrap(),
        std::env::temp_dir().as_os_str().as_encoded_bytes(),
    );
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn macos_shell_can_connect_to_a_local_listener() {
    use std::io::{Read, Write};
    let root = directory();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = std::thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match listener.accept() {
                Ok((mut socket, _)) => {
                    socket.set_nonblocking(false).unwrap();
                    socket
                        .set_read_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    let mut request = [0; 4096];
                    let count = socket.read(&mut request).unwrap();
                    assert!(request[..count].starts_with(b"GET / HTTP/"));
                    socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nnetwork").unwrap();
                    return;
                }
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        && Instant::now() < deadline =>
                {
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(error) => panic!("listener did not receive the request: {error}"),
            }
        }
    });
    let output = execute(
        root.path(),
        "shell",
        json!({"command": format!("/usr/bin/curl -fsS --max-time 3 http://localhost:{port}/")}),
    )
    .await;
    let server_result = server.join();
    assert!(output.unwrap().contains("network"));
    server_result.unwrap();
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn macos_shell_can_validate_local_https() {
    let root = directory();
    let workspace = root.path().join("workspace");
    fs::create_dir(&workspace).unwrap();
    let cert = workspace.join("cert.pem");
    let key = root.path().join("key.pem");
    let generated = tokio::process::Command::new("/usr/bin/openssl")
        .args([
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-days",
            "1",
            "-subj",
            "/CN=localhost",
            "-keyout",
        ])
        .arg(&key)
        .arg("-out")
        .arg(&cert)
        .output()
        .await
        .unwrap();
    assert!(generated.status.success());
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let mut server = tokio::process::Command::new("/usr/bin/openssl")
        .args(["s_server", "-quiet", "-accept", &port.to_string(), "-cert"])
        .arg(&cert)
        .arg("-key")
        .arg(&key)
        .arg("-www")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if tokio::net::TcpStream::connect(("127.0.0.1", port))
                .await
                .is_ok()
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    let output = execute(
        &workspace,
        "shell",
        json!({"command": format!("/usr/bin/curl -fsS --max-time 5 --cacert cert.pem https://localhost:{port}/")}),
    ).await;
    server.kill().await.unwrap();
    assert!(output.unwrap().contains("Exit code: 0"));
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn macos_scope_reaches_the_model_before_any_shell_call() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let provider = FakeProvider::new(vec![answer()]);
    let conversation = runtime(&workspace, provider.clone());
    complete(conversation.submit("Inspect the project".into()).unwrap()).await;
    let requests = provider.requests.lock().unwrap();
    let request = &requests[0];
    assert!(request.instructions.contains(&format!(
        "Working directory ($WORKSPACE): {}",
        workspace.display()
    )));
    let description = &request
        .tools
        .iter()
        .find(|tool| tool.name == "shell")
        .unwrap()
        .description;
    for expected in ["normal OS permissions", "$WORKSPACE", "$SESSION", "$TMPDIR"] {
        assert!(description.contains(expected), "missing {expected}");
    }
}

#[tokio::test]
async fn shell_environment_fixture() {
    let Ok(root) = std::env::var("EXEC_TEST_ENV_FIXTURE") else {
        return;
    };
    let output = execute(
        std::path::Path::new(&root),
        "shell",
        json!({"command":"printf '%s' \"${EXEC_TOOL_TEST_SECRET-unset}\""}),
    )
    .await
    .unwrap();
    assert!(output.contains("unset"));
    assert!(!output.contains("synthetic-test-value") && !output.contains("injected"));
}
#[tokio::test]
async fn shell_does_not_inherit_secrets_or_startup_injection() {
    let root = directory();
    let startup = root.path().join("startup.sh");
    fs::write(&startup, "printf injected").unwrap();
    let status = tokio::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "shell_environment_fixture"])
        .env("EXEC_TEST_ENV_FIXTURE", root.path())
        .env("EXEC_TOOL_TEST_SECRET", "synthetic-test-value")
        .env("BASH_ENV", startup)
        .status()
        .await
        .unwrap();
    assert!(status.success());
}
#[tokio::test]
async fn shell_bounds_large_output_while_draining() {
    let root = directory();
    let out=execute(root.path(),"shell",json!({"command":"printf 'first\n'; head -c 200000 /dev/zero | tr '\\0' x; printf '\nlast'"})).await.unwrap();
    assert!(out.len() <= 32768);
    for s in ["first", "last", "Output truncated"] {
        assert!(out.contains(s));
    }
}
#[tokio::test]
async fn shell_timeout_terminates_invocation_retaining_diagnostics() {
    let root = directory();
    let start = Instant::now();
    let error = execute(
        root.path(),
        "shell",
        json!({"command":"printf started; sleep 30","timeout_seconds":1}),
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(
        error.contains("timed out") && error.contains("started"),
        "{error}"
    );
    assert!(start.elapsed() < Duration::from_secs(4));
}
#[tokio::test]
async fn shell_cancellation_cleans_process_group_including_term_resistant_child() {
    let root = directory();
    let cancel = CancellationToken::new();
    let p=prepare(root.path(),"shell",json!({"command":"trap '' TERM; sleep 30 & child=$!; printf '%s' \"$child\" > child.pid.tmp; mv child.pid.tmp child.pid; wait","timeout_seconds":5}),cancel.clone()).await.unwrap();
    let task = tokio::spawn(p.execute());
    let pid = wait_file(&root.path().join("child.pid")).await;
    cancel.cancel();
    assert!(
        task.await
            .unwrap()
            .unwrap_err()
            .to_string()
            .contains("interrupted")
    );
    // Check from the test harness, not a different sandbox that would be
    // forbidden to inspect the original process even if it were still alive.
    let status = tokio::process::Command::new("/bin/ps")
        .args([
            "-o",
            "stat=",
            "-p",
            &pid.parse::<u32>().unwrap().to_string(),
        ])
        .output()
        .await
        .unwrap();
    assert!(status.stderr.is_empty(), "{:?}", status);
    let state = std::str::from_utf8(&status.stdout).unwrap().trim();
    assert!(
        state.is_empty() || state.starts_with('Z'),
        "Child still running: {state}"
    );
}
#[tokio::test]
async fn real_shell_cancellation_retains_diagnostics_and_stops_inference() {
    let root = directory();
    let p = FakeProvider::new(vec![response(vec![
        tool_call(
            "shell",
            json!({"command":"printf started; printf ready > ready; sleep 30","timeout_seconds":5}),
        ),
        ProviderEvent::Done,
    ])]);
    let c = runtime(root.path(), p.clone());
    let run = c.submit("Run".into()).unwrap();
    let a = approval(&c).await;
    c.resolve_approval(&run.operation_id, &a.id, true);
    wait_file(&root.path().join("ready")).await;
    c.cancel(&run.operation_id);
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(p.count(), 1);
    assert_eq!(outcomes(&c), [ToolOutcome::Interrupted]);
    assert!(c.snapshot().messages[2].text().contains("started"));
    assert!(
        c.snapshot().messages[2]
            .text()
            .contains("may have had effects")
    );
}
#[tokio::test]
async fn runtime_denial_never_starts_real_shell() {
    let root = directory();
    let p = FakeProvider::new(vec![
        response(vec![
            tool_call("shell", json!({"command":"touch must-not-exist"})),
            ProviderEvent::Done,
        ]),
        answer(),
    ]);
    let c = runtime(root.path(), p);
    let run = c.submit("Run".into()).unwrap();
    let a = approval(&c).await;
    c.resolve_approval(&run.operation_id, &a.id, false);
    complete(run).await;
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 0);
    assert_eq!(outcomes(&c), [ToolOutcome::Denied]);
}
struct WrappedShell {
    conversation: Arc<Mutex<Option<Arc<Conversation>>>>,
}
struct WrappedPrepared {
    inner: Box<dyn PreparedTool>,
    conversation: Arc<Mutex<Option<Arc<Conversation>>>>,
}
#[async_trait::async_trait]
impl Tool for WrappedShell {
    fn definition(&self) -> ToolDefinition {
        exec_agent::tools::create_shell_tool().definition()
    }
    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        Ok(Box::new(WrappedPrepared {
            inner: exec_agent::tools::create_shell_tool()
                .prepare(args, context)
                .await?,
            conversation: self.conversation.clone(),
        }))
    }
}
#[async_trait::async_trait]
impl PreparedTool for WrappedPrepared {
    fn approval(&self) -> Option<&str> {
        self.inner.approval()
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        let result = self.inner.execute().await?;
        assert!(result.starts_with("Exit code: 0"));
        let c = self.conversation.lock().unwrap().as_ref().unwrap().clone();
        assert!(c.cancel(&c.snapshot().operation.unwrap().id));
        Ok(result)
    }
}
async fn cancel_boundary(executor: bool) {
    let root = directory();
    let reference = Arc::new(Mutex::new(None::<Arc<Conversation>>));
    let p = FakeProvider::new(vec![response(vec![
        tool_call(
            "shell",
            json!({"command":"printf effect >> effects; printf '%s' $$ > shell.pid","timeout_seconds":2}),
        ),
        ProviderEvent::Done,
    ])]);
    let tools = if executor {
        vec![Arc::new(WrappedShell {
            conversation: reference.clone(),
        }) as Arc<dyn Tool>]
    } else {
        create_workspace_tools()
    };
    let mut config = options(p.clone(), tools);
    config.workspace = root.path().to_string_lossy().into();
    if !executor {
        let reference = reference.clone();
        config.checkpoint = Some(checkpoint(move |r| {
            let reference = reference.clone();
            async move {
                if r.operation.as_ref().is_some_and(|o| o.state.active())
                    && r.messages.iter().any(|m| matches!(m, Message::Tool { .. }))
                {
                    let c = reference.lock().unwrap().as_ref().unwrap().clone();
                    assert!(c.cancel(&r.operation.unwrap().id));
                }
                Ok(())
            }
        }));
    }
    let c = Conversation::new(config, None).unwrap();
    c.attach_session(root.path().canonicalize().unwrap());
    *reference.lock().unwrap() = Some(c.clone());
    let (_, mut events) = c.subscribe();
    let run = c.submit("Run once".into()).unwrap();
    let id = run.operation_id.clone();
    let a = approval(&c).await;
    c.resolve_approval(&id, &a.id, true);
    assert_eq!(complete(run).await.state, OperationState::Interrupted);
    assert_eq!(
        fs::read_to_string(root.path().join("effects")).unwrap(),
        "effect"
    );
    assert_eq!(p.count(), 1);
    let kinds = event_kinds(&mut events);
    assert_eq!(
        kinds
            .iter()
            .filter(|e| matches!(e, EventKind::ToolStarted { .. }))
            .count(),
        1
    );
    assert_eq!(
        kinds
            .iter()
            .filter(|e| matches!(e, EventKind::ToolFinished { .. }))
            .count(),
        1
    );
    assert_eq!(outcomes(&c), [ToolOutcome::Completed]);
    assert!(c.snapshot().messages[2].text().starts_with("Exit code: 0"));
    assert!(!c.busy());
    assert!(!c.cancel(&id));
    assert!(c.snapshot().active_tool_call_id.is_none());
    *reference.lock().unwrap() = None;
}
#[tokio::test]
async fn cancellation_at_real_executor_return_preserves_effects_once() {
    cancel_boundary(true).await;
}
#[tokio::test]
async fn cancellation_at_real_result_publication_preserves_effects_once() {
    cancel_boundary(false).await;
}
