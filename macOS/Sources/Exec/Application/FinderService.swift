import AppKit

@MainActor final class FinderService: NSObject {
    // Services can launch Exec before the library has finished restoring.
    private var pending: Selection?
    weak var windows: SessionWindows? {
        didSet {
            guard let windows, let pending else { return }
            self.pending = nil
            do { try open(pending, in: windows) }
            catch { windows.library.error = error.localizedDescription }
        }
    }

    @objc(askExec:userData:error:)
    func askExec(_ pasteboard: NSPasteboard, userData: String?, error message: AutoreleasingUnsafeMutablePointer<NSString?>) {
        do {
            guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  !urls.isEmpty, urls.count == pasteboard.pasteboardItems?.count else {
                throw ExecError("Select local files or a folder in Finder.")
            }
            guard pending == nil else { throw ExecError("Wait for Exec to finish opening the previous selection.") }
            let selection = try Selection(urls)
            if let windows { try open(selection, in: windows) }
            else { pending = selection }
            NSApplication.shared.activate()
        } catch { message.pointee = error.localizedDescription as NSString }
    }

    private func open(_ selection: Selection, in windows: SessionWindows) throws {
        guard windows.library.canModify, windows.library.pendingNewConversation == nil else {
            throw ExecError("Finish the current session change in Exec, then try again.")
        }
        windows.startConversation(.folder(selection.workspace, draft: selection.draft))
    }

    struct Selection {
        let workspace: URL
        let draft: String

        init(_ urls: [URL]) throws {
            guard let first = urls.first, urls.allSatisfy(\.isFileURL) else {
                throw ExecError("Select local files or a folder in Finder.")
            }
            let parent = first.deletingLastPathComponent()
            for url in urls {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey])
                if urls.count == 1, values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true {
                    workspace = url
                    draft = ""
                    return
                }
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      url.deletingLastPathComponent() == parent else {
                    throw ExecError("Choose one folder or regular files from the same folder.")
                }
            }
            workspace = parent
            // A fresh editor starts at offset zero. Leave space above the editable context.
            let names = urls.map { String(reflecting: $0.lastPathComponent) }.joined(separator: ", ")
            draft = "\n\nSelected \(urls.count == 1 ? "file" : "files"): \(names)"
        }
    }
}
