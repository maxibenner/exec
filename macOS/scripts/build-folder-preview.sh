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
# Like probe-sidebar.sh, compile a diagnostic copy. Only the outer grouping,
# move offsets and extra context-menu actions differ from the actual sidebar.
source ./scripts/shared-transcript.sh
sidebar=Sources/Exec/Features/Sessions/SessionSidebar.swift
for hook in 'ForEach(sessions) { group in' '.onMove { offsets, destination in' 'action("Rename…"'; do
    [[ $(grep -Fc "$hook" "$sidebar") == 1 ]] || { echo "Missing sidebar hook: $hook" >&2; exit 1; }
done
sed '
    s/^private struct SidebarSessionGroup:/struct SidebarSessionGroup:/
    /^struct SessionSidebar: View {$/a\
    @Environment(Organizer.self) private var organizer
    /^private struct ParentSessionContextMenu: View {$/a\
    @Environment(Organizer.self) private var organizer
    /[.]listStyle([.]sidebar)/a\
        .animation(rowAnimation, value: organizer.displayedFolders.map { $0.id })\
        .contextMenu(forSelectionType: UUID.self) { ids in\
            if let id = ids.first, rootIDs.contains(id) {\
                Button("Create Folder with Session…") { organizer.newFolder(with: id) }\
            } else {\
                Button("Create Folder…") { organizer.newFolder() }\
            }\
        }
    /SessionContextMenu(items: \[/a\
            .action("Create Folder with Session…", enabled: true) { organizer.newFolder(with: session.id) }, .separator,
    /action("Rename…"/a\
            .action("Move to Folder…", enabled: true) { organizer.moving = session.id },
    /ForEach(sessions) { group in/c\
            PreviewRows(sections: organizer.sections(sessions), store: store) { group in
    /[.]onMove { offsets, destination in/,/^            }$/d
' "$sidebar" > "$staging/SessionSidebar.swift"
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(
    find Sources/Exec ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' \
        ! -name ExecApp.swift ! -name SparkleUpdater.swift ! -name SessionSidebar.swift | sort
)
swiftc -swift-version 6 -parse-as-library -whole-module-optimization -target "$(uname -m)-apple-macosx26.0" \
    -I "$exec_transcript_bin/Modules" -L "$exec_transcript_bin" -lExecTranscript \
    -F "$webrtc_slice" -framework WebRTC -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "${sources[@]}" "$staging/SessionSidebar.swift" Tools/FolderPreview/*.swift -o "$bundle/Contents/MacOS/FolderPreview"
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
<key>CFBundleIdentifier</key><string>local.exec.folder-preview</string>
<key>UTExportedTypeDeclarations</key><array><dict>
<key>UTTypeIdentifier</key><string>local.exec.folder-preview.folder</string>
<key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict><dict>
<key>UTTypeIdentifier</key><string>local.exec.folder-preview.session</string>
<key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict></array>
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
