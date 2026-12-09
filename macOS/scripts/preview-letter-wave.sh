#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/.build/LetterWavePreview.app"
mkdir -p "$app/Contents/MacOS"
staging="$(mktemp -d "$PWD/.build/.letter-wave.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
swiftc -O -swift-version 6 -parse-as-library \
    ../shared/ExecTranscript/Sources/ExecTranscript/NeuralPulse.swift \
    Sources/Exec/Features/Transcript/LetterWave.swift \
    Sources/Exec/Features/Transcript/WorkingIndicator{,Probe}.swift \
    Tools/Benchmarks/{ToolSignalStudies,LetterWavePreview}.swift -o "$staging/LetterWavePreview"
mv "$staging/LetterWavePreview" "$app/Contents/MacOS/LetterWavePreview"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>LetterWavePreview</string>
<key>CFBundleIdentifier</key><string>local.exec.letter-wave-preview</string>
<key>CFBundleName</key><string>Letter Wave Preview</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
open -n "$app"
