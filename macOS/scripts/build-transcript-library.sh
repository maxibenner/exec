#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
name="Transcript Component Library"
bundle_id="local.exec.transcript-library"
demo_flags=()
case "$#:${1:-}" in
    0:) ;;
    1:--selection-loupe)
        name="Selection Loupe Test"
        bundle_id="local.exec.selection-loupe-test"
        demo_flags=(-D SELECTION_LOUPE)
        ;;
    *) printf 'Usage: %s [--selection-loupe]\n' "$0" >&2; exit 2 ;;
esac
source ./scripts/shared-transcript.sh

staging="$(mktemp -d "$PWD/.build/.transcript-library.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/$name.app"
mkdir -p "$bundle/Contents/MacOS" dist

# Like the transcript benchmark, use the real message row without changing its production visibility.
sed 's/^private struct MessageView:/struct MessageView:/' Sources/Exec/Features/Transcript/TranscriptView.swift > "$staging/TranscriptView.swift"
linked_text=Sources/Exec/UI/Rendering/LinkedText.swift
if [[ "$bundle_id" == "local.exec.selection-loupe-test" ]]; then
    # Substitute a demo-only subclass to observe when TextKit's drag tracking returns.
    sed -e 's/final class TextView: NSTextView/class TextView: NSTextView/' \
        -e 's/let view = TextView(frame:/let view = SelectionLoupeTextView(frame:/' \
        "$linked_text" > "$staging/LinkedText.swift"
    linked_text="$staging/LinkedText.swift"
fi
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(
    find Sources/Exec ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' \
        ! -name ExecApp.swift ! -name ChatView.swift ! -name SparkleUpdater.swift ! -name TranscriptView.swift ! -name LinkedText.swift | sort
)
swiftc -swift-version 6 -parse-as-library -whole-module-optimization ${demo_flags[@]+"${demo_flags[@]}"} "${exec_transcript_flags[@]}" \
    "${sources[@]}" "$linked_text" "$staging/TranscriptView.swift" Tools/TranscriptLibrary/*.swift \
    -o "$bundle/Contents/MacOS/TranscriptComponentLibrary"
copy_exec_transcript_resources "$bundle/Contents/Resources"
ditto Tools/TranscriptLibrary/PreviewWorkspace "$bundle/Contents/Resources/PreviewWorkspace"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>TranscriptComponentLibrary</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleName</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

identity="${SIGNING_IDENTITY:-$(git config --local --get exec.signingIdentity 2>/dev/null || true)}"
if [[ -z "$identity" || "$identity" == "-" ]]; then
    if [[ "${REQUIRE_STABLE_SIGNING:-0}" == "1" ]]; then
        printf 'Stable signing requires SIGNING_IDENTITY or git config exec.signingIdentity.\n' >&2
        exit 1
    fi
    printf 'Signing the transcript preview ad hoc (no configured identity).\n' >&2
    codesign --force --sign - "$bundle"
else
    codesign --force --options runtime --timestamp --sign "$identity" "$bundle"
fi

# Keep a running copy's executable inode intact when rebuilding.
destination="$PWD/dist/$name.app"
if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
mv "$bundle" "$destination"
printf '%s\n' "$destination"
