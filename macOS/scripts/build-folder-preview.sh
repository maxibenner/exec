#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

name="Folder Preview"
identity="${SIGNING_IDENTITY:-$(git config --local --get exec.signingIdentity 2>/dev/null || true)}"
options=(--force)
if [[ -z "$identity" || "$identity" == "-" ]]; then
    if [[ "${REQUIRE_STABLE_SIGNING:-0}" == "1" ]]; then
        echo 'Stable signing requires SIGNING_IDENTITY or git config exec.signingIdentity.' >&2
        exit 1
    fi
    echo 'Signing Folder Preview ad hoc (no configured identity).' >&2
    identity="-"
else
    options+=(--options runtime --timestamp)
fi

mkdir -p dist
staging="$(mktemp -d "$PWD/dist/.folder-preview.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/$name.app"
mkdir -p "$bundle/Contents/MacOS"
# Compile only the mock library and its window, never the Exec target or helper.
swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx26.0" \
    Tools/FolderPreview/*.swift -o "$bundle/Contents/MacOS/FolderPreview"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>FolderPreview</string>
<key>CFBundleIdentifier</key><string>local.exec.folder-preview</string>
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
