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
# Compile diagnostic copies of the real sidebar and menu with preview-only
# grouping, drag handling, folder actions and shortcut order.
source ./scripts/shared-transcript.sh
sidebar=Sources/Exec/Features/Sessions/SessionSidebar.swift
for hook in 'if let workspace = session.workspace {' 'let shortcutIDs = rootIDs.prefix(9)' 'ForEach(sessions) { group in' '.onMove { offsets, destination in' 'action("Rename…"'; do
    [[ $(grep -Fc "$hook" "$sidebar") == 1 ]] || { echo "Missing sidebar hook: $hook" >&2; exit 1; }
done
sed '
    s/^private struct SidebarSessionGroup:/struct SidebarSessionGroup:/
    /^struct SessionSidebar: View {$/a\
    @Environment(Organizer.self) private var organizer
    /^private struct ParentSessionContextMenu: View {$/a\
    @Environment(Organizer.self) private var organizer
    /let shortcutIDs = rootIDs.prefix(9)/c\
        let tree = organizer.outline(sessions)\
        let shortcutIDs = tree.shortcuts.map { $0.session.id }
    /if let workspace = session.workspace {/,/^            }$/ {
        s/if let workspace = session.workspace {/if let workspace = session.workspace, !workspace.isEmpty {/
        s/^            }$/            } else { Text("—") }/
    }
    /^        List {$/d
    /^        [.]listStyle([.]sidebar)$/d
    /SessionContextMenu(items: \[/a\
            .action("Create Folder with Session…", enabled: true) { organizer.newFolder(with: session.id) }, .separator,
    /action("Rename…"/a\
            .action("Move to Folder…", enabled: true) { organizer.moving = session.id },
    /ForEach(sessions) { group in/c\
        PreviewRows(tree: tree, store: store) { group in
    /[.]onMove { offsets, destination in/,/^        }$/d
' "$sidebar" > "$staging/SessionSidebar.swift"
commands=Sources/Exec/Features/Sessions/SessionCommands.swift
[[ $(grep -Fc 'ForEach(store.sessionShortcuts,' "$commands") == 1 ]] || { echo 'Missing session shortcut hook' >&2; exit 1; }
sed '
    /^struct SessionCommands: Commands {$/a\
    let organizer: Organizer
    s/ForEach(store.sessionShortcuts,/ForEach(organizer.outline(SidebarSessionGroup.snapshot(store)).shortcuts,/
' "$commands" > "$staging/SessionCommands.swift"
# Resolve the neighbor before deleting, while the current sidebar still contains
# the target. Leave the library's confirmation, cascade and failure handling intact.
library=Sources/Exec/Backend/ChatLibrary.swift
for hook in 'let rows = sidebarSessions.map' 'let nextID: UUID? = parentID ?? rows.firstIndex' 'if removed.contains(id) || currentRemoved {'; do
    [[ $(grep -Fc "$hook" "$library") == 1 ]] || { echo "Missing deletion hook: $hook" >&2; exit 1; }
done
sed '
    /^@MainActor @Observable final class ChatLibrary {$/a\
    @ObservationIgnored var deletionNeighbor: ((ChatLibrary, UUID) -> UUID?)?
    /let rows = sidebarSessions.map/d
    /let nextID: UUID? = parentID ?? rows.firstIndex/,/^        }$/c\
        let nextID = parentID ?? deletionNeighbor?(self, id)
    s/if removed.contains(id) || currentRemoved {/if currentRemoved {/
' "$library" > "$staging/ChatLibrary.swift"
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(
    find Sources/Exec ../shared/ExecRemote/Sources/ExecRemote -name '*.swift' \
        ! -name ExecApp.swift ! -name SparkleUpdater.swift ! -name SessionSidebar.swift ! -name SessionCommands.swift ! -name ChatLibrary.swift | sort
)
swiftc -swift-version 6 -parse-as-library -whole-module-optimization -target "$(uname -m)-apple-macosx26.0" \
    -I "$exec_transcript_bin/Modules" -L "$exec_transcript_bin" -lExecTranscript \
    -F "$webrtc_slice" -framework WebRTC -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "${sources[@]}" "$staging/SessionSidebar.swift" "$staging/SessionCommands.swift" "$staging/ChatLibrary.swift" Tools/FolderPreview/*.swift -o "$bundle/Contents/MacOS/FolderPreview"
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
