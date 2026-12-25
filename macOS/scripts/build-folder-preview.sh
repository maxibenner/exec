#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

name="Folder Preview"
identifier="local.exec.folder-preview"
flags=(-D FOLDER_MOTION_CHECK)
if [[ $# -gt 1 ]]; then echo "Usage: $0 [--blue-selection]" >&2; exit 2; fi
case "${1:-}" in
    '') ;;
    --blue-selection)
        name="Sidebar Preview"
        identifier="local.exec.sidebar-preview"
        flags+=(-D BLUE_SELECTION_PREVIEW)
        ;;
    *) echo "Usage: $0 [--blue-selection]" >&2; exit 2 ;;
esac
identity="${SIGNING_IDENTITY:-$(git config --local --get exec.signingIdentity 2>/dev/null || true)}"
options=(--force)
if [[ -z "$identity" || "$identity" == "-" ]]; then
    if [[ "${REQUIRE_STABLE_SIGNING:-0}" == "1" ]]; then
        echo 'Stable signing requires SIGNING_IDENTITY or git config exec.signingIdentity.' >&2
        exit 1
    fi
    echo "Signing $name ad hoc (no configured identity)." >&2
    identity="-"
else
    options+=(--options runtime --timestamp)
fi

mkdir -p dist
staging="$(mktemp -d "$PWD/dist/.folder-preview.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/$name.app"
mkdir -p "$bundle/Contents/MacOS"
# Use the production sidebar and library with a synthetic transport only.
source ./scripts/shared-transcript.sh
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(
    find Sources/Exec ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' \
        ! -name ExecApp.swift ! -name SparkleUpdater.swift | sort
)
swiftc "${flags[@]}" -swift-version 6 -parse-as-library -whole-module-optimization -target "$(uname -m)-apple-macosx26.0" \
    -I "$exec_transcript_bin/Modules" -L "$exec_transcript_bin" -lExecTranscript \
    -F "$webrtc_slice" -framework WebRTC -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "${sources[@]}" Tools/FolderPreview/*.swift -o "$bundle/Contents/MacOS/FolderPreview"
copy_exec_transcript_resources "$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/Frameworks"
ditto "$webrtc_slice/WebRTC.framework" "$bundle/Contents/Frameworks/WebRTC.framework"
cp "$webrtc_slice/../LICENSE" "$bundle/Contents/Resources/WebRTC-LICENSE.txt"
codesign "${options[@]}" --sign "$identity" "$bundle/Contents/Frameworks/WebRTC.framework"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FolderPreview</string>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
</dict></plist>
PLIST
codesign "${options[@]}" --sign "$identity" "$bundle"
codesign --verify --strict "$bundle"

destination="$PWD/dist/$name.app"
if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
mv "$bundle" "$destination"
printf '%s\n' "$destination"
