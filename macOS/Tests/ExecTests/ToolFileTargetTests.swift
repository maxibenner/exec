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
