# Private live site inspection

`build-app.sh` signs `Contents/Helpers/HTMLInspect.app` and pins its executable digest into `exec-agent`. The helper compiles independently of the app viewer. It requires the Mac App Sandbox, outbound network access, and WebKit. There is no runtime override or desktop capture fallback. Rebuild the agent after re-signing the helper.

Each process loads one HTTP(S) URL in a hidden, nonpersistent web view with no native page bridge. For a local file the agent starts the same dedicated read-only origin used for display and stops it when inspection ends. Scripts can read the entire site directory and make network requests. For these files only, the agent passes `--local-site` so the helper sets `--exec-native-accent` on the main document at that origin. Online URLs load directly. No agent credentials or host file paths are passed to WebKit.

Stdin: big-endian UInt16 width and height in CSS pixels, then the UTF-8 URL through EOF. Stdout: up to 8 KiB of JSON facts, NUL, then the PNG viewport snapshot. An isolated content world samples untrusted text (1,024 UTF-16 units), layout and observed error counts shortly after load. The caller clears the environment, discards stderr and kills/reaps the process on cancellation or deadline. Only the next model decision can receive the pixels; they are not saved to the session or transcript.

From `macOS`, run `bash Tools/HTMLInspect/check.sh` for a standalone signed build and a synthetic loopback WebKit check. From `backend`, run `cargo test --locked --offline --lib tools::inspect_html` for framing and cancellation checks.
