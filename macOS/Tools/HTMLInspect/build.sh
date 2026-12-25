#!/bin/bash
# Called from macOS by build-app.sh. A nested bundle keeps the sandbox container
# and bundle identity distinct from both Exec and exec-agent, even when run directly.
set -euo pipefail
app="$1" id="$2" minimum="$3" identity="$4"; shift 4
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>exec-html-inspect</string>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>$minimum</string>
<key>LSUIElement</key><true/>
<key>NSAppTransportSecurity</key><dict>
    <key>NSAllowsArbitraryLoadsInWebContent</key><true/>
</dict>
</dict></plist>
PLIST
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -O -target "$(uname -m)-apple-macosx$minimum" \
    Tools/HTMLInspect/Inspect.swift Sources/Exec/Features/Transcript/InlineSiteAccent.swift \
    -o "$app/Contents/MacOS/exec-html-inspect"
codesign "$@" --sign "$identity" --entitlements Tools/HTMLInspect/Sandbox.entitlements "$app"
