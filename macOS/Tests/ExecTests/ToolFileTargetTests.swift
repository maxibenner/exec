import Foundation

struct ToolFileTargetTests {
    func routesFileLinksAtClickTime() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let document = root.appendingPathComponent("notes.txt")
        try "notes".write(to: document, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: document.path)
        try expect(ToolFileTarget(path: "$SESSION/notes.txt") == nil)
        let target = ToolFileTarget(path: document.lastPathComponent)
        try expect(target?.openAction(in: root) == .defaultApp(document))
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: document.path)
        try expect(target?.openAction(in: root) == .textEditor(document))

        let page = root.appendingPathComponent("tuner one.html")
        try "<!doctype html>".write(to: page, atomically: true, encoding: .utf8)
        func publication(_ path: String, _ directory: String) -> SitePublication {
            SitePublication(messageID: UUID(), path: path, root: directory, preferredHeight: nil)
        }
        let site = publication("$SESSION/tuner one.html", "$SESSION/")
        guard let link = ToolFileTarget.published(site, session: root) else {
            throw CheckFailure(description: "Missing session file link")
        }
        try expect(link.prefix + link.target.directory == "$SESSION/" && link.target.filename == "tuner one.html")
        try expect(link.target.openAction(in: link.root) == .defaultApp(page))
        let absolute = ToolFileTarget.published(publication(page.path, root.path), session: nil)
        try expect(absolute.flatMap { $0.target.openAction(in: $0.root) } == .defaultApp(page))
        try expect(ToolFileTarget.published(publication("$SESSION/../outside.html", "$SESSION/"), session: root) == nil)
        try expect(ToolFileTarget.published(publication(site.path, "$SESSION/deck"), session: root) == nil)
        try expect(ToolFileTarget.published(site, session: nil) == nil)
        try files.removeItem(at: page)
        try files.createSymbolicLink(at: page, withDestinationURL: document)
        try expect(link.target.openAction(in: link.root) == nil)

        // Launchers can run on double-click even without a POSIX execute bit.
        let launcher = root.appendingPathComponent("build.COMMAND")
        try "# fixture".write(to: launcher, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: launcher.path)
        try expect(ToolFileTarget(path: launcher.lastPathComponent)?.openAction(in: root) == .textEditor(launcher))

        // An old link must not follow a replacement symlink or open a missing file.
        try files.removeItem(at: document)
        try expect(target?.openAction(in: root) == nil)
        try files.createSymbolicLink(at: document, withDestinationURL: launcher)
        try expect(target?.openAction(in: root) == nil)
    }
}
