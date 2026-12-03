#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
# Integration checks launch only this checkout's helper with temporary profiles,
# no inherited provider credentials, no Keychain and no live inference.
cargo="${CARGO:-$(command -v cargo || true)}"
if [[ -z "$cargo" && -x "$HOME/.cargo/bin/cargo" ]]; then cargo="$HOME/.cargo/bin/cargo"; fi
if [[ -z "$cargo" ]]; then printf 'Rust/Cargo is required for integration checks.\n' >&2; exit 1; fi
minimum_macos="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Resources/Info.plist)"
MACOSX_DEPLOYMENT_TARGET="$minimum_macos" CARGO_TARGET_DIR="$PWD/.build/backend" CARGO_PROFILE_RELEASE_STRIP=none \
    "$cargo" build --manifest-path ../backend/Cargo.toml --locked --release --bin exec-agent
source ./scripts/shared-transcript.sh
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(
    # Settings tests inject update actions; never start the live updater in tests.
    find Sources/Exec Tests/ExecTests ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' ! -name ExecApp.swift ! -name SparkleUpdater.swift | sort
)
swiftc -swift-version 6 -parse-as-library "${exec_transcript_flags[@]}" "${sources[@]}" -o .build/exec-checks
copy_exec_transcript_resources .build
.build/exec-checks
# Launch the native event checks as a foreground app. A bare CLI can lose key
# status between posted events even though its editor and draft are correct.
# Only this temporary test bundle is ad hoc signed; no Keychain access is needed.
ui=$(mktemp -d "$PWD/.build/ui-checks.XXXXXX")
trap 'rm -rf "$ui"' EXIT
app="$ui/Exec UI Checks.app"
mkdir -p "$app/Contents/MacOS"
cp .build/exec-checks "$app/Contents/MacOS/ExecUIChecks"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>ExecUIChecks</string>
    <key>CFBundleIdentifier</key><string>local.exec.tests.ui</string>
    <key>CFBundleName</key><string>Exec UI Checks</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
run_ui_checks() {
    local out="$ui/stdout" err="$ui/stderr"
    : > "$out"; : > "$err"
    open -n -W --stdout "$out" --stderr "$err" "$app" --args --composer-events "$@"
    cat "$out"; cat "$err" >&2
    # open -W waits but does not propagate the child exit code. A crash, timeout,
    # empty filter, or partial pass must not count as a successful suite.
    tail -1 "$out" | grep -Eq '^([1-9][0-9]*)/\1 composer event checks passed\.$'
}
# Keep the separate 60s watchdogs; never retry a failed event or repair fork focus.
run_ui_checks --filter 'Forked composers'
run_ui_checks --exclude-filter 'Forked composers'
# A real @main App Window catches navigation/SwiftUI flush ordering that an
# NSHostingView + NSWindow cannot. Three forks include two after sidebar reveal.
./scripts/probe-composer-scene.sh --screen=0 --speed=slow --sidebar=hidden --forks=3
# Assert real intermediate presentation frames, not just final sidebar geometry.
# These use isolated synthetic sessions and never capture the user's screen.
# Include empty catalogs, metadata echoes and native collapse/reveal lifecycles.
lifecycle=(--empty-lifecycle --parent-echo --hidden-updates --cycle-sidebar)
# Sample release-like optimized code: measurement overhead must not dominate a fade.
PROBE_OPTIMIZE=1 ./scripts/probe-sidebar.sh --check --verify-detectors "${lifecycle[@]}" --output .build/sidebar-motion.json
.build/sidebar-animation-probe --check --reduce-motion --reveal-sidebar "${lifecycle[@]}" --output .build/sidebar-reduced.json
