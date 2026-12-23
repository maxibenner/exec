import AppKit
import ExecTranscript
import UniformTypeIdentifiers

/// Validates local file targets separately from the provider-controlled display text.
struct ToolFileTarget {
    let directory: String
    let filename: String
    private let components: [Substring]

    init?(path: String) {
        guard !path.hasPrefix("/"), !path.hasPrefix("$SESSION/"), !path.hasPrefix("$WORKSPACE/"),
              path.utf8.count <= 4096, !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let components = path.split(separator: "/")
        guard let last = components.last, last != ".", !components.contains(".."),
              !path.hasSuffix("/") else { return nil }
        self.components = components.filter { $0 != "." }
        filename = String(last)
        directory = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
    }

    enum OpenAction: Equatable {
        case defaultApp(URL)
        case textEditor(URL)
    }

    func openAction(in workspace: URL) -> OpenAction? {
        guard workspace.isFileURL else { return nil }
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let file = components.reduce(root) { $0.appendingPathComponent(String($1)) }
        // Match workspace tools: do not follow symlinks inside the workspace.
        guard file.resolvingSymlinksInPath().standardizedFileURL.path == file.standardizedFileURL.path,
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey, .contentTypeKey]),
              values.isRegularFile == true, values.isAliasFile != true else { return nil }
        if values.contentType?.conforms(to: .executable) == true ||
            Self.launcherExtensions.contains(file.pathExtension.lowercased()) ||
            FileManager.default.isExecutableFile(atPath: file.path) {
            return .textEditor(file)
        }
        return .defaultApp(file)
    }

    private static let launcherExtensions: Set<String> = [
        "command", "terminal", "workflow", "shortcut", "scpt", "webloc", "inetloc", "url"
    ]
}

extension ToolFileTarget {
    /// A site is a completed publication. Resolve its portable session path
    /// locally, or bind an absolute entry to the directory it published.
    static func published(_ site: SitePublication, session: URL?) -> (target: Self, root: URL, prefix: String)? {
        guard let directory = site.root, !directory.isEmpty,
              site.path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/") else { return nil }
        let prefix: String, root: URL
        if site.path.hasPrefix("$SESSION/"), let session {
            prefix = "$SESSION/"
            root = session
        } else if site.path.hasPrefix("/") {
            prefix = "/"
            root = URL(fileURLWithPath: "/", isDirectory: true)
        } else {
            return nil
        }
        guard let target = Self(path: String(site.path.dropFirst(prefix.count))) else { return nil }
        return (target, root, prefix)
    }

    @MainActor func headerLink(in root: URL, prefix: String = "") -> ToolHeaderLink {
        ToolHeaderLink(prefix: prefix + directory, text: filename, color: AppColors.systemAccent) {
            let workspace = NSWorkspace.shared
            switch self.openAction(in: root) {
            case .defaultApp(let file):
                if !workspace.open(file) { NSSound.beep() }
            case .textEditor(let file):
                // The file's own default app might run it. Ask for the plain-text handler instead.
                guard let editor = workspace.urlForApplication(toOpen: .plainText) else {
                    NSSound.beep()
                    return
                }
                workspace.open([file], withApplicationAt: editor, configuration: .init()) { @Sendable _, error in
                    if error != nil { DispatchQueue.main.async { NSSound.beep() } }
                }
            case nil:
                NSSound.beep()
            }
        }
    }
}
