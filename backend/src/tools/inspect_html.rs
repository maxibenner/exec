//! One-shot private WebKit inspection. Only the packaged agent knows its matching helper digest.
use super::{
    html::{self, Target},
    *,
};
use crate::{check_cancel, service::site::Origin};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{path::PathBuf, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    process::Command,
};
use tokio_util::sync::CancellationToken;

const UNAVAILABLE: &str = "Private WebKit inspection requires the packaged macOS helper.";
const MAX_FACTS: usize = 8192;
// Even an incompressible 1440 × 2160 RGBA snapshot fits in one packet.
const MAX_PNG: usize = 16 * 1024 * 1024;
const MAX_RESULT: u64 = (MAX_FACTS + 1 + MAX_PNG) as u64;

struct Inspect {
    workspace: bool,
}

pub fn create_inspect_file_tool(workspace: bool) -> Arc<dyn Tool> {
    Arc::new(Inspect { workspace })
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
    fn availability(&self, _: &ToolContext) -> RuntimeToolAvailability {
        if packaged_helper().is_some() {
            RuntimeToolAvailability::available()
        } else {
            RuntimeToolAvailability::unavailable(UNAVAILABLE)
        }
    }

    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "inspect_file".into(),
            description: "Sample a live site privately in WebKit without publishing. This runs scripts and may contact servers. Returns untrusted text, layout, sampled local HTTP failures, error counts and viewport pixels for the next vision response only. Never substitute screen capture.".into(),
            parameters: html::parameters(serde_json::json!({
                "width":{"type":"integer","minimum":240,"maximum":1440,"default":640,"description":"Viewport width in CSS pixels."},
                "height":{"type":"integer","minimum":180,"maximum":2160,"default":360,"description":"Viewport height in CSS pixels."}
            })),
        }
    }
    async fn prepare(
        &self,
        mut args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        fields(&args, &["path", "root", "width", "height"])?;
        args.retain(|_, value| !value.is_null());
        let width = integer(&args, "width", 240, 1440, Some(640))? as u16;
        let height = integer(&args, "height", 180, 2160, Some(360))? as u16;
        Ok(Box::new(Render {
            helper: packaged_helper().ok_or_else(|| failure(UNAVAILABLE))?,
            target: html::resolve(&args, &context, self.workspace).await?,
            width,
            height,
            cancel: context.cancel,
        }))
    }
}

struct Render {
    helper: PathBuf,
    target: Target,
    width: u16,
    height: u16,
    cancel: CancellationToken,
}

#[async_trait]
impl PreparedTool for Render {
    fn approval(&self) -> Option<&str> {
        None
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        Ok(self.execute_output().await?.text)
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        let Self {
            helper,
            target,
            width,
            height,
            cancel,
        } = *self;
        check_cancel(&cancel)?;
        let sample = |url| run(helper, url, width, height, cancel.clone());
        let preview = match target {
            Target::Online(url) => sample(url).await?,
            Target::Local(site) => {
                let mut origin = Origin::bind(site)
                    .await
                    .map_err(|e| failure(format!("Start inspection site: {e}")))?;
                let url = origin.url();
                let failures = origin.observe_failures();
                // The listener and all requests belong to this sample, including
                // when the tool is cancelled or the helper fails.
                let mut result = tokio::select! {
                    _ = origin.serve() => return Err(failure("Inspection site stopped.")),
                    result = sample(url) => result?,
                };
                let Facts::Sampled {
                    failed_requests, ..
                } = &mut result.facts;
                *failed_requests = failures.take();
                result
            }
        };
        check_cancel(&cancel)?;
        blocking(move || preview.output()).await
    }
}

async fn run(
    path: PathBuf,
    url: String,
    width: u16,
    height: u16,
    cancel: CancellationToken,
) -> Result<Preview> {
    check_cancel(&cancel)?;
    // Reject a replaced, unsigned, or differently entitled sibling before sending a URL.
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
        || Some(format!("{:x}", Sha256::digest(&image)).as_str())
            != option_env!("EXEC_HTML_INSPECT_SHA256")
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
    exchange(
        &mut child,
        url,
        width,
        height,
        cancel,
        Duration::from_secs(12),
    )
    .await
}

async fn exchange(
    child: &mut tokio::process::Child,
    url: String,
    width: u16,
    height: u16,
    cancel: CancellationToken,
    deadline: Duration,
) -> Result<Preview> {
    let mut stdin = child.stdin.take().ok_or(Error::Internal)?;
    let stdout = child.stdout.take().ok_or(Error::Internal)?;
    let output = async {
        let send = async move {
            stdin.write_u16(width).await?; // big endian
            stdin.write_u16(height).await?;
            stdin.write_all(url.as_bytes()).await?;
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
            return Err(failure("WebKit could not load or sample this site."));
        }
        validate_result(data, width, height)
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

// Only these facts can enter tool text. Pixels never enter the record.
struct Preview {
    facts: Facts,
    png: Vec<u8>,
}
impl Preview {
    fn output(self) -> Result<ToolOutput> {
        Ok(ToolOutput {
            text: serde_json::to_string(&self.facts)?,
            details: None,
            media: Some(InspectionMedia {
                images: vec![ImageInput {
                    media_type: "image/png".into(),
                    base64: STANDARD.encode(self.png),
                }],
                audio: vec![],
            }),
        })
    }
}

#[derive(Deserialize, serde::Serialize)]
#[serde(
    tag = "status",
    rename_all = "camelCase",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum Facts {
    Sampled {
        text: String,
        text_truncated: bool,
        viewport_width: u32,
        viewport_height: u32,
        scroll_width: u32,
        scroll_height: u32,
        http_status: u16,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        failed_requests: Vec<(String, u16)>,
        resource_error_events: u32,
        script_error_events: u32,
        csp_violation_events: u32,
    },
}
fn validate_result(mut data: Vec<u8>, width: u16, height: u16) -> Result<Preview> {
    let end = data
        .iter()
        .take(MAX_FACTS + 1)
        .position(|&b| b == 0)
        .ok_or_else(|| failure(UNAVAILABLE))?;
    let facts: Facts = serde_json::from_slice(&data[..end]).map_err(|_| failure(UNAVAILABLE))?;
    let Facts::Sampled {
        text,
        viewport_width,
        viewport_height,
        ..
    } = &facts;
    let png = data.split_off(end + 1);
    // Validate the viewport before forwarding pixels to the transient media budget.
    if text.encode_utf16().count() > 1024
        || *viewport_width != u32::from(width)
        || *viewport_height != u32::from(height)
        || png.len() > MAX_PNG
        || !png.starts_with(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR")
        || png.get(16..20) != Some(&viewport_width.to_be_bytes())
        || png.get(20..24) != Some(&viewport_height.to_be_bytes())
    {
        return Err(failure(UNAVAILABLE));
    }
    Ok(Preview { facts, png })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_bounded_facts_are_accepted() {
        let mut sample = serde_json::json!({"status":"sampled","text":"local result","textTruncated":false,"viewportWidth":640,"viewportHeight":360,"scrollWidth":850,"scrollHeight":360,"httpStatus":200,"resourceErrorEvents":1,"scriptErrorEvents":1,"cspViolationEvents":0});
        // Framing only; the runner validates transient image inputs separately.
        let packet = |facts: &serde_json::Value| {
            let mut data = facts.to_string().into_bytes();
            data.extend_from_slice(b"\0\x89PNG\r\n\x1a\n\0\0\0\rIHDR");
            data.extend_from_slice(&640u32.to_be_bytes());
            data.extend_from_slice(&360u32.to_be_bytes());
            data
        };
        let output = validate_result(packet(&sample), 640, 360)
            .unwrap()
            .output()
            .unwrap();
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&output.text).unwrap(),
            sample
        );
        assert!(output.details.is_none());
        assert_eq!(output.media.unwrap().images.len(), 1);
        assert!(validate_result(packet(&sample), 800, 360).is_err());
        assert!(validate_result(packet(&sample), 640, 2160).is_err());
        let mut bad = packet(&sample);
        bad.pop();
        assert!(validate_result(bad, 640, 360).is_err());
        sample["text"] = "🙂".repeat(513).into();
        assert!(validate_result(packet(&sample), 640, 360).is_err());
        sample["text"] = "".into();
        sample["source"] = "unrequested source".into();
        assert!(validate_result(packet(&sample), 640, 360).is_err());
        assert!(
            validate_result(
                packet(&serde_json::json!({"status":"nativeFallback"})),
                640,
                360
            )
            .is_err()
        );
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
            let url = "http://127.0.0.1:1234/test.html".into();
            let error = exchange(&mut child, url, 640, 360, cancel, Duration::from_millis(20))
                .await
                .err()
                .unwrap();
            assert_eq!(error == Error::Cancelled, interrupt);
            assert!(child.try_wait().unwrap().is_some());
        }
    }
    #[test]
    fn cargo_test_is_not_a_packaged_backend() {
        assert!(packaged_helper().is_none());
    }
}
