#!/bin/bash
# Called from macOS by scripts/build-app.sh.
set -euo pipefail
app="$1" id="$2" minimum="$3" identity="$4"; shift 4
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>QuickAssist</string>
<key>CFBundleName</key><string>Exec Quick Assist</string>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist)</string>
<key>LSMinimumSystemVersion</key><string>$minimum</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -O -target "$(uname -m)-apple-macosx$minimum" \
    Tools/QuickAssist/QuickAssist.swift -o "$app/Contents/MacOS/QuickAssist"
codesign "$@" --sign "$identity" "$app"
