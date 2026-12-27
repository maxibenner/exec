#if DEBUG && targetEnvironment(simulator)
import Foundation
import ExecRemote
import UIKit

/// Simulator-only data for UI regression checks. Inject a fake transport and
/// in-memory host storage, exercising the real store lifecycle without Keychain
/// or network access.
@MainActor final class RemoteUIFixture {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("--ui-fixture") }
    static let preferences: UserDefaults = {
        let suite = "com.numbersoffice.exec.remote.ui-fixture"
        let preferences = UserDefaults(suiteName: suite)!
        preferences.removePersistentDomain(forName: suite)
        return preferences
    }()

    private enum DemoMac: UInt8, CaseIterable {
        case studio = 0x11, travel = 0x22

        var name: String { self == .studio ? "Studio Mac" : "Travel Mac" }
        var project: String { self == .studio ? "Horizon" : "Fieldnotes" }
        var workspace: String { "/Fixture/Projects/\(project)" }
        var titles: [String] {
            switch self {
            case .studio:
                ["Polish the dashboard layout", "Review keyboard navigation", "Fix chart export colors",
                 "Update the design tokens", "Draft the 2.4 release notes", "Refresh dashboard snapshots"]
            case .travel:
                ["Add offline reading mode", "Triage flaky sync tests", "Tidy up article imports",
                 "Review onboarding copy", "Improve search relevance", "Plan the next TestFlight build"]
            }
        }
    }

    static func makeWorkspace() -> HostWorkspace {
        let arguments = ProcessInfo.processInfo.arguments
        let unpaired = arguments.contains("--unpaired-fixture")
        let demos = !unpaired && arguments.contains("--multi-host-fixture") ? DemoMac.allCases : []
        let demoRecords = demos.map { demo in
            (demo: demo, host: SavedHost(name: demo.name, credential: credential(named: demo.name, marker: demo.rawValue),
                                         discoveredHostType: .mac))
        }
        let hosts: [SavedHost]
        if unpaired {
            hosts = []
        } else if demoRecords.isEmpty {
            hosts = [SavedHost(name: "UI Fixture", credential: credential(named: "UI Fixture"))]
        } else {
            hosts = demoRecords.map { $0.host }
        }
        let initialDemo: DemoMac = arguments.contains("--travel-mac-fixture") ? .travel : .studio
        let selectedID = demoRecords.first { $0.demo == initialDemo }?.host.id ?? hosts.first?.id
        var saved = SavedHosts(hosts: hosts, selectedID: selectedID)
        return HostWorkspace(load: { saved }, save: { saved = $0 }, makeStore: { record, saveCredential in
            let demo = demoRecords.first { $0.host.id == record.id }?.demo
            return RemoteUIFixture(demo: demo).makeStore(for: record, saveCredential: saveCredential)
        })
    }

    private static func credential(named name: String, marker: UInt8 = 0) -> PairedHost {
        let invitation = try! RemoteJSON.object([
            "version": .number(1), "relay": .string("ws://127.0.0.1:1"),
            "route": .string(String(repeating: String(format: "%02x", UInt32(marker)), count: 32)),
            "hostKey": .string(Data(repeating: marker, count: 32).base64EncodedString()),
            "expires": .number(0), "localDevelopment": .bool(true)
        ]).decoded(PairingInvitation.self)
        return PairedHost(invitation: invitation, deviceName: name)
    }

    private let demo: DemoMac?
    private let folders: [String: [String]]
    private init(demo: DemoMac?) {
        self.demo = demo
        var folders = Self.baseFolders
        if let demo {
            folders["/Fixture/Projects", default: []].append(demo.project)
            folders[demo.workspace] = []
        }
        self.folders = folders
    }

    private func makeStore(for record: SavedHost, saveCredential: @escaping (PairingUpdate) throws -> Void) -> RemoteStore {
        let arguments = ProcessInfo.processInfo.arguments
        let offlineActions = arguments.contains("--offline-actions-fixture")
        let recovering = arguments.contains("--recovering-host-fixture")
        let queuedRecovery = arguments.contains("--offline-reconnect-fixture")
        let coldOffline = arguments.contains("--cold-offline-fixture")
        let delayedStartup = arguments.contains("--delayed-startup-fixture")
        let transport = FixtureTransport(fixture: self)
        let store = RemoteStore(client: transport, clientLabel: { Self.preferences.string(forKey: ClientLabel.key) },
                                loadHost: { record.credential }, saveHost: saveCredential, sleep: { delay in
            // Allow one batched offline layout sample (including a sheet
            // presentation), then exercise the real observer's automatic retry.
            // Tests must still verify the banner survived their offline sample.
            let connected = await transport.isConnected
            let interval = recovering && !connected ? (queuedRecovery ? 20.0 : 30.0) : delay
            try await Task.sleep(for: .seconds(interval))
        }, hostIsActive: false)
        if !delayedStartup {
            store.conversations = conversations
            store.library = library
            store.models = models
        }
        if offlineActions, !coldOffline, case .object(var cached) = snapshot("fixture-1") {
            // Keep a completed transcript resident, as after losing a previously
            // connected host, so offline checks exercise real scroll content.
            cached["operation"] = conversations[0]["operation"]
            store.selected = "fixture-1"
            store.snapshot = .object(cached)
            store.selected = nil
        }
        if arguments.contains("--open-composer-fixture") {
            store.selected = "fixture-1"
            if arguments.contains("--composer-attachments-fixture"), let target = store.attachmentTarget {
                let photo = Self.composerPhoto()
                store.addAttachments([
                    .init(kind: .photo, name: "Alpine.jpg", data: photo, preview: photo),
                    .init(kind: .file, name: "Guide.txt", data: Data("Synthetic trail notes".utf8))
                ], to: target)
            }
        }
        return store
    }

    private static func composerPhoto() -> Data {
        let size = CGSize(width: 96, height: 96)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { context in
            UIColor.systemCyan.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.systemYellow.setFill()
            UIBezierPath(ovalIn: CGRect(x: 61, y: 12, width: 23, height: 23)).fill()
            UIColor.systemIndigo.setFill()
            let ridge = UIBezierPath()
            ridge.move(to: CGPoint(x: 0, y: 66))
            ridge.addLine(to: CGPoint(x: 34, y: 23))
            ridge.addLine(to: CGPoint(x: 56, y: 58))
            ridge.addLine(to: CGPoint(x: 71, y: 44))
            ridge.addLine(to: CGPoint(x: 96, y: 68))
            ridge.addLine(to: CGPoint(x: 96, y: 96))
            ridge.addLine(to: CGPoint(x: 0, y: 96))
            ridge.close()
            ridge.fill()
        }
    }

    private static let activityTime = Date().timeIntervalSince1970 * 1000
    private var conversations: [RemoteJSON] {
        let titles = demo?.titles
        let count = titles?.count ?? (ProcessInfo.processInfo.arguments.contains("--recovering-host-fixture") ? 12 : 6)
        let interval: Double = demo == nil ? 1000 : 15 * 60 * 1000
        // Deliberately reuse these IDs on both Macs; only the active host's rows should render.
        return (1...count).map { index in
            var metadata: [String: RemoteJSON] = [
                "title": .string(titles?[index - 1] ?? "Session \(index)"),
                "activityAt": .number(Self.activityTime - Double(index) * interval)
            ]
            if ProcessInfo.processInfo.arguments.contains("--subagent-fixture"), [2, 3].contains(index) {
                metadata["parent"] = .object(["sessionId": .string("fixture-1")])
            }
            let id = (index == 1 ? TranscriptUIFixture.lightboxSessionID : nil) ?? "fixture-\(index)"
            return .object(["id": .string(id), "workspace": .string(demo?.workspace ?? "/Fixture/Workspace"),
                            "operation": .object(["state": .string(ProcessInfo.processInfo.arguments.contains("--activity-fixture")
                                ? ["running", "awaiting_approval", "cancelling", "completed", "failed", "completed"][index - 1] : "completed")]),
                            "metadata": .object(metadata)])
        }
    }
    private var models: [RemoteJSON] {
        [.object(["id": .string("fixture/reasoning"), "name": .string("Fixture Reasoning"),
                  "defaultEffort": .string("high"),
                  "efforts": .array([.object(["id": .string("low"), "name": .string("Low")]),
                                     .object(["id": .string("high"), "name": .string("High")])])]),
         .object(["id": .string("fixture/basic"), "name": .string("Fixture Basic"), "efforts": .array([])])]
    }
    private var updatedLibrary: RemoteJSON?
    private var promptSaves = 0
    private var library: RemoteJSON {
        let disabled: [String]
        if ProcessInfo.processInfo.arguments.contains("--orchestration-defaults-fixture") {
            disabled = ["shell", "delegate", "wait", "temporarily_unavailable"]
        } else {
            disabled = ProcessInfo.processInfo.arguments.contains("--all-tools-enabled") ? [] : ["shell"]
        }
        return updatedLibrary ?? .object(["defaultModel": .string("fixture/reasoning"), "automaticTitles": .bool(true),
                 "defaultDisabledTools": .array(disabled.map(RemoteJSON.string)),
                 "defaultAskTools": .array(["edit_file", "generate_image", "show_file", "take_screenshot"].map(RemoteJSON.string)),
                 "settings": .object(["systemPrompt": .string("Synthetic fixture instructions"),
                                      "autoApprove": .bool(true), "effort": .string("high")])])
    }
    private static let baseFolders: [String: [String]] = [
        "/": ["Fixture"], "/Fixture": ["Projects", "Workspace"],
        "/Fixture/Projects": ["Example"], "/Fixture/Projects/Example": [],
        "/Fixture/Workspace": ["Sources", "Tests", "Unavailable"],
        "/Fixture/Workspace/Sources": ["App"], "/Fixture/Workspace/Sources/App": [],
        "/Fixture/Workspace/Tests": []
    ]
    private var terminalGranted = false
    private var created: [RemoteJSON] = []
    private var deleted: Set<String> = []
    fileprivate func request(_ method: String, _ path: String, body: RemoteJSON?, resumedToolReply: Bool) async throws -> RemoteJSON {
        if demo == nil, let response = try await TranscriptUIFixture.request(method, path, body: body, resumedToolReply: resumedToolReply) { return response }
        if method == "DELETE" {
            try await Task.sleep(for: .seconds(3))
            if ProcessInfo.processInfo.arguments.contains("--delete-fails") { throw RemoteFailure("Fixture deletion failed.") }
            deleted.insert(String(path.split(separator: "/").last!))
            return .null
        }
        if method == "POST", path == "/v1/tools/availability" {
            if ProcessInfo.processInfo.arguments.contains("--slow-tool-availability") {
                try await Task.sleep(for: .seconds(10))
            }
            let restricted = ProcessInfo.processInfo.arguments.contains("--tool-availability-fixture")
            var statuses: [String: RemoteJSON] = [:]
            for name in body?["names"].array.compactMap(\.string) ?? [] {
                // Exercise unknown as well as inherited checked/unchecked false.
                if restricted, name == "generate_image" { continue }
                statuses[name] = .object([
                    "available": .bool(!restricted || !["take_screenshot", "shell"].contains(name)),
                    "reason": .string("Fixture availability reason must not be displayed.")
                ])
            }
            return .object(statuses)
        }
        if method == "POST", path == "/v1/workspaces/browse" {
            return try await browse(body?["path"].string ?? "/Fixture")
        }
        if method == "POST", path == "/v1/conversations/fixture-1/approvals" {
            guard body == .object(["approvalID": .string("terminal-request"), "operationID": .string("run"),
                                   "approved": .bool(true), "remember": .bool(true)]) else {
                throw RemoteFailure("Expected a session grant.")
            }
            terminalGranted = true
            return .null
        }
        if method == "POST", path == "/v1/conversations" {
            return try create(body ?? .null)
        }
        if method == "GET", path == "/v1/conversations" {
            if !deleted.isEmpty, ProcessInfo.processInfo.arguments.contains("--refresh-fails") {
                throw RemoteFailure("Fixture refresh failed.")
            }
            return .array((conversations + created).filter { !deleted.contains($0["id"].string ?? "") })
        }
        if method == "GET", path == "/v1/models" { return .array(models) }
        if method == "PATCH", path == "/v1/library" { return try await patchLibrary(body ?? .null) }
        if method == "GET", path == "/v1/library" {
            if updatedLibrary != nil, ProcessInfo.processInfo.arguments.contains("--settings-refresh-fails") {
                throw RemoteFailure("Fixture settings refresh failed.")
            }
            return library
        }
        if method == "GET", path.hasPrefix("/v1/conversations/"), path.contains("/sync") {
            let id = String(path.split(separator: "/")[2])
            if ProcessInfo.processInfo.arguments.contains("--session-title-fixture") {
                try await Task.sleep(for: .seconds(5))
            }
            let full = snapshot(id)
            let messages = full["messages"].array
            let incremental = path.contains("?after=")
            guard case .object(var fields) = full else { throw RemoteFailure("Invalid UI fixture.") }
            fields["messages"] = .array(incremental ? Array(messages.suffix(1)) : messages)
            return .object(["snapshot": .object(fields),
                            "offset": .number(incremental ? Double(max(0, messages.count - 1)) : 0),
                            "total": .number(Double(messages.count)), "reset": .bool(!incremental),
                            "prefix": messages.isEmpty ? .null : .string(String(repeating: "a", count: 64))])
        }
        throw RemoteFailure("Unsupported UI fixture request.")
    }
    private func patchLibrary(_ body: RemoteJSON) async throws -> RemoteJSON {
        guard case .object(let patch) = body, case .object(var fields) = library,
              patch.keys.allSatisfy({ ["automaticTitles", "defaultModel", "settings", "defaultDisabledTools", "defaultAskTools"].contains($0) }) else {
            throw RemoteFailure("Invalid fixture settings patch.")
        }
        if patch["defaultModel"] != nil, ProcessInfo.processInfo.arguments.contains("--slow-model-save") {
            try await Task.sleep(for: .seconds(5))
            if ProcessInfo.processInfo.arguments.contains("--model-save-fails") {
                throw RemoteFailure("Fixture rejected the model.")
            }
        }
        if body["settings"]["systemPrompt"].string != nil {
            promptSaves += 1
            if ProcessInfo.processInfo.arguments.contains("--slow-settings-save") {
                try await Task.sleep(for: .seconds(3))
            }
            if promptSaves == 1, ProcessInfo.processInfo.arguments.contains("--settings-save-fails") {
                // Simulate another client's edit arriving on a background read
                // after rejection. A dirty, unfocused draft must survive it.
                fields["automaticTitles"] = .bool(false)
                fields["settings"] = .object(["systemPrompt": .string("Refreshed fixture instructions"),
                                              "autoApprove": .bool(true), "effort": .string("high")])
                updatedLibrary = .object(fields)
                throw RemoteFailure("Fixture settings save failed.")
            }
        }
        for (key, value) in patch {
            if key == "settings" {
                guard case .object(let changes) = value, case .object(var settings) = fields[key],
                      changes.keys.allSatisfy({ ["autoApprove", "systemPrompt"].contains($0) }) else {
                    throw RemoteFailure("Invalid fixture agent settings.")
                }
                settings.merge(changes) { _, new in new }
                fields[key] = .object(settings)
            } else { fields[key] = value }
        }
        updatedLibrary = .object(fields)
        return library
    }
    private func browse(_ path: String) async throws -> RemoteJSON {
        // Leave time to inspect the pending page, choose the enclosing folder,
        // or go up and open Tests before the delayed Sources reply arrives.
        let args = ProcessInfo.processInfo.arguments
        if (path == "/Fixture/Workspace/Sources" && args.contains("--slow-folders"))
            || (path == "/Fixture/Workspace" && args.contains("--slow-workspace")) {
            try await Task.sleep(for: .seconds(5))
        }
        guard let children = folders[path] else { throw RemoteFailure("Fixture folder is unavailable.") }
        let directories: [RemoteJSON] = children.map { name in
            .object(["name": .string(name), "path": .string(path == "/" ? "/\(name)" : "\(path)/\(name)")])
        }
        return .object(["path": .string(path), "parent": path == "/" ? .null : .string((path as NSString).deletingLastPathComponent),
                        "directories": .array(directories), "truncated": .bool(false)])
    }
    private func create(_ body: RemoteJSON) throws -> RemoteJSON {
        guard case .object(let fields) = body, let workspace = fields["workspace"],
              workspace == .null || workspace.string.flatMap({ folders[$0] }) != nil,
              models.contains(where: { $0["id"] == body["model"] }) else {
            throw RemoteFailure("Invalid fixture session configuration.")
        }
        if ProcessInfo.processInfo.arguments.contains("--orchestration-defaults-fixture") {
            guard fields["disabledTools"] == .array(["shell", "temporarily_unavailable"].map(RemoteJSON.string)),
                  fields["settings"] == library["settings"] else {
                throw RemoteFailure("Fixture creation must enable orchestration and preserve other host defaults.")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--creation-permissions-fixture") {
            let expected = Set(library["defaultAskTools"].array.compactMap(\.string)).union(ToolCapability.web.tools)
            guard Set(body["askTools"].array.compactMap(\.string)) == expected else {
                throw RemoteFailure("Fixture creation must apply the draft web permission.")
            }
        }
        let disabled: [RemoteJSON]
        if let selection = fields["disabledTools"] {
            let supported = Set(RemoteSessionCreation.tools.map(\.id) + library["defaultDisabledTools"].array.compactMap(\.string))
            guard case .array(let names) = selection,
                  names.allSatisfy({ $0.string.map(supported.contains) ?? false }),
                  Set(names.compactMap(\.string)).count == names.count else {
                throw RemoteFailure("Invalid fixture tool selection.")
            }
            disabled = names
        } else {
            disabled = library["defaultDisabledTools"].array
        }
        let index = created.count + 1
        let value: RemoteJSON = .object([
            "id": .string("fixture-new-\(index)"), "workspace": workspace, "model": body["model"],
            "configuration": .object(["model": body["model"], "settings": fields["settings"] ?? library["settings"]]),
            "metadata": .object(["title": .string("New Session \(index)"), "disabledTools": .array(disabled),
                                  "askTools": fields["askTools"] ?? library["defaultAskTools"],
                                  "activityAt": .number(Date().timeIntervalSince1970 * 1000)]),
            "messages": .array([]), "operation": .object(["state": .string("completed")])
        ])
        created.append(value)
        return value
    }
    private func snapshot(_ id: String) -> RemoteJSON {
        if let demo, let row = conversations.first(where: { $0.id == id }), case .object(var fields) = row {
            fields["messages"] = .array([
                .object(["id": .string("demo-request"), "role": .string("user"), "text": row["metadata"]["title"]]),
                .object(["id": .string("demo-reply"), "role": .string("assistant"),
                         "text": .string("I’ve added a first pass in \(demo.project) for review.")])
            ])
            return .object(fields)
        }
        if id == "fixture-1", ProcessInfo.processInfo.arguments.contains("--composer-attachments-fixture") {
            return .object([
                "id": .string(id), "metadata": .object(["title": .string("Trail Guide")]),
                "operation": .object(["state": .string("completed")]),
                "messages": .array([
                    .object(["id": .string("trail-request"), "role": .string("user"), "text": .string("Let’s update the trail guide.")]),
                    .object(["id": .string("trail-reply"), "role": .string("assistant"), "text": .string("Which photo should go on the cover?")])
                ])
            ])
        }
        if ProcessInfo.processInfo.arguments.contains("--approval-fixture"), id == "fixture-1" {
            return .object([
                "id": .string(id), "model": .string("fixture/basic"), "messages": .array([]),
                "metadata": .object(["title": .string("Terminal request"), "disabledTools": .array([]),
                                     "askTools": .array(terminalGranted ? [] : [.string("shell")])]),
                "operation": .object(["id": .string("run"), "state": .string(terminalGranted ? "completed" : "awaiting_approval")]),
                "approval": terminalGranted ? .null : .object([
                    "id": .string("terminal-request"), "operationID": .string("run"),
                    "description": .string("Show current directory"), "call": .object(["name": .string("shell")])
                ])
            ])
        }
        if ProcessInfo.processInfo.arguments.contains("--bubble-fixture") {
            return .object(["id": .string(id), "metadata": .object(["title": .string("Bubble Width")]),
                "operation": .object(["state": .string("completed")]),
                "messages": .array(["Short", "A longer user message that wraps onto multiple lines in the same bubble width.", "One more"].enumerated().map { index, text in
                    .object(["id": .string("bubble-\(index)"), "role": .string("user"), "text": .string(text)])
                })])
        }
        if ProcessInfo.processInfo.arguments.contains("--tool-fixture") {
            let calls: [RemoteJSON] = ["first", "second"].map { call in
                .object(["id": .string(call), "name": .string("shell"),
                         "arguments": .object(["command": .string(call == "first" ? "pwd" : "sleep 5")])])
            }
            return .object([
                "id": .string(id), "metadata": .object(["title": .string("Tool Group")]),
                "messages": .array([
                    .object(["id": .string("user"), "role": .string("user"), "text": .string("Check the workspace")]),
                    .object(["id": .string("assistant"), "role": .string("assistant"), "text": .string(""), "calls": .array(calls)]),
                    .object(["id": .string("result"), "role": .string("tool"), "callID": .string("first"),
                             "text": .string("/Fixture/Workspace"), "outcome": .string("completed")])]),
                "operation": .object(["id": .string("fixture-operation"), "state": .string("running")]),
                "activeToolCallID": .string("second")
            ])
        }
        if let value = created.first(where: { $0.id == id }) { return value }
        var messages: [RemoteJSON] = (1...40).map { index in
            .object(["id": .string("message-\(index)"), "role": .string(index.isMultiple(of: 2) ? "user" : "assistant"),
                     "text": .string("\(id) message \(index)\nThis is an isolated transcript for checking native navigation underlap, scrolling, and composer spacing."),
                     "status": .string("completed")])
        }
        if ProcessInfo.processInfo.arguments.contains("--settings-fixture") {
            messages += [
                .object(["id": .string("shell-calls"), "role": .string("assistant"), "text": .string(""), "calls": .array([
                    .object(["id": .string("described-shell"), "name": .string("shell"), "arguments": .object([
                        "command": .string("printf 'fixture output'"), "description": .string("Print fixture output")])]),
                    .object(["id": .string("legacy-shell"), "name": .string("shell"), "arguments": .object([
                        "command": .string("pwd"), "description": .string("  ")])])])]),
                .object(["id": .string("shell-result"), "role": .string("tool"), "callID": .string("described-shell"),
                         "text": .string("Exit code: 0\nfixture output"), "outcome": .string("completed")]),
                .object(["id": .string("legacy-result"), "role": .string("tool"), "callID": .string("legacy-shell"),
                         "text": .string("Exit code: 0\n/Fixture/Workspace"), "outcome": .string("completed")])
            ]
        }
        if ProcessInfo.processInfo.arguments.contains("--queue-scroll-fixture") {
            messages.append(.object(["id": .string("queue-tail"), "role": .string("assistant"),
                                     "text": .string("Latest assistant reply."), "status": .string("completed")]))
        }
        let titlePrefix = ProcessInfo.processInfo.arguments.contains("--session-title-fixture") ? "Loaded Session" : "Session"
        return .object(["id": .string(id), "metadata": .object(["title": .string("\(titlePrefix) \(id.split(separator: "-").last ?? "")")]),
                        "messages": .array(messages),
                        "operation": .object(["id": .string("fixture-operation"), "state": .string("running")])])
    }
}

private actor FixtureTransport: RemoteTransport {
    private let fixture: RemoteUIFixture
    var isConnected = false
    private var connectionAttempts = 0
    private var folderConnectionLost = false
    private var resumedToolReply: Bool {
        connectionAttempts > 1 && ProcessInfo.processInfo.arguments.contains("--resume-tool-fixture")
    }

    init(fixture: RemoteUIFixture) { self.fixture = fixture }

    func connect(_ host: PairedHost) async throws -> RemoteHostType? {
        connectionAttempts += 1
        let arguments = ProcessInfo.processInfo.arguments
        if connectionAttempts == 1, arguments.contains("--delayed-startup-fixture")
            || arguments.contains("--delayed-host-failure-fixture") {
            try await Task.sleep(for: .seconds(10))
        }
        if resumedToolReply {
            // Leave the foreground transcript observable before any fresh read can succeed.
            try await Task.sleep(for: .seconds(12))
        }
        if folderConnectionLost {
            guard arguments.contains("--recover-folder-read") else { throw RemoteFailure("Fixture host is offline.") }
            try await Task.sleep(for: .seconds(4))
        }
        if arguments.contains("--settings-offline") || arguments.contains("--offline-actions-fixture")
            || (arguments.contains("--recovering-host-fixture") && connectionAttempts == 1) {
            throw RemoteFailure("Fixture host is offline.")
        }
        isConnected = true
        return arguments.contains("--server-host-fixture") ? .server : .mac
    }
    func disconnect() { isConnected = false }
    func request(_ method: String, _ path: String, body: RemoteJSON?) async throws -> RemoteJSON {
        // Opening a cold session issues a read too. Hold its synthetic failure
        // until after the pending first handshake, so focus can be tested before
        // any actual failure without changing the store's failure latch.
        if ProcessInfo.processInfo.arguments.contains("--delayed-host-failure-fixture"), !isConnected {
            try await Task.sleep(for: .seconds(10))
        }
        if ProcessInfo.processInfo.arguments.contains("--offline-actions-fixture") {
            // An offline Send must stay buffered, never even attempt a fake command.
            precondition(method == "GET", "Offline actions must not dispatch host mutations.")
        }
        guard isConnected else { throw RemoteFailure("Fixture is disconnected.") }
        if !folderConnectionLost, ProcessInfo.processInfo.arguments.contains("--folder-disconnect-fixture"),
           method == "POST", path == "/v1/workspaces/browse", body?["path"].string == "/Fixture/Workspace/Sources" {
            folderConnectionLost = true
            isConnected = false
            throw RemoteFailure("Fixture folder connection lost.")
        }
        return try await fixture.request(method, path, body: body, resumedToolReply: resumedToolReply)
    }
}
#endif
