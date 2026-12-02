# Private HTML and SVG inspection

`build-app.sh` signs `Contents/Helpers/HTMLInspect.app` before building `exec-agent`, pinning the helper's SHA-256 into the packaged agent. There is no runtime override. Bare Cargo and non-macOS hosts can inspect owned PNG/JPEG images but cannot render HTML/SVG. A missing WindowServer, failed WebKit launch, or unenforced sandbox causes inspection to fail; no alternate renderer is tried. Rebuild the agent if re-signing the helper.

The helper compiles only the shared `VisualWidget` value/factory, `VisualWidgetDocument`, `VisualWidgetSurface`, and its probe. WebKit requires a client entitlement even for local schemes. The helper sandbox overrides the **matching** `(remote ip)` rule to deny outbound IP. Before taking a draft it verifies the App Sandbox entitlement and kernel denial for both IP families using numeric UDP peer selection (no datagrams sent). No user-selected file, shared container, or Keychain access groups are requested. The nonpersistent web view additionally enforces the same Lockdown, scheme, CSP, and resource/navigation restrictions as chat.

One request per process. Stdin is a two-byte big-endian viewport width, then UTF-8 `name NUL source` (255-byte basename; source up to 24 KiB). Stdout is up to 8 KiB of JSON facts, NUL, then up to 3 MiB of PNG. No file paths or URLs cross this interface. The caller clears the environment, runs in `/`, discards stderr, and kills/reaps on cancellation or deadline.

An isolated content world samples a hidden light-appearance viewport 240–1,440 CSS pixels wide (default 640) by 360 high. WebKit snapshots **only its own sealed view**. An undecoded SVG, fallback, or failed WebKit view produces no usable preview; there is no desktop capture. Text is untrusted and clipped to 1,024 UTF-16 units. Error and policy-event counts cover observed events, not all denied loads or future asynchronous changes. Pixel bytes are delivered separately to image-capable chat models; they are not part of tool text or rendered in the transcript.

Offline native checks: from `macOS`, run `bash Tools/HTMLInspect/check.sh`. Run `cargo test --locked --offline --lib tools::inspect_html` from `backend`.
