#if canImport(ExecTranscript)
import ExecTranscript
#endif

/// Provider-neutral options, copied into per-session settings without modifying
/// the host's shared defaults.
public enum RemoteSessionCreation {
    public typealias Tool = ToolDisplayMetadata

    /// Flat configuration order matching macOS's visible Inspect/Modify/Execute
    /// groups. Display metadata does not grant capabilities or bypass approvals.
    public static let tools: [Tool] = [
        "list_files", "read_file", "inspect_media", "search_text", "web_search", "fetch_content",
        "show_file", "take_screenshot",
        "edit_file", "generate_image", "create_illustration", "annotate_screen", "shell"
    ].map { ToolDisplayMetadata(name: $0) }

    /// The prospective configuration actually sent by `body`, with no provider
    /// inference or frontend binding. Availability never changes tool selection.
    public struct AvailabilityQuery: Hashable, Sendable {
        public let model: String
        public let searchModel: String?

        public init(model: RemoteJSON, settings: RemoteJSON) {
            self.model = model["id"].string ?? ""
            self.searchModel = settings["searchModel"].string
        }

        public var body: RemoteJSON {
            var fields: [String: RemoteJSON] = [
                "names": .array(RemoteSessionCreation.tools.map { .string($0.id) }),
                "model": .string(model)
            ]
            if let searchModel { fields["searchModel"] = .string(searchModel) }
            return .object(fields)
        }
    }

    /// Missing/malformed statuses remain unknown, not available. Reasons are not
    /// presentation state: changing only a reason must not redraw the selector.
    public static func availabilityStatuses(_ response: RemoteJSON) -> [String: Bool] {
        var statuses: [String: Bool] = [:]
        for tool in tools {
            if case .bool(let available) = response[tool.id]["available"] {
                statuses[tool.id] = available
            }
        }
        return statuses
    }

    private static let alwaysEnabledTools: Set<String> = ["delegate", "wait"]

    /// Older libraries and session snapshots can still carry the retired opt-out.
    public static func migratedDisabledTools(_ names: [String]) -> [String] {
        var disabled = Set(names)
        // Only a recognizable legacy opt-out fans out. Modern editing, authoring and showing stay independent.
        if disabled.remove("show_visual") != nil { disabled.formUnion(["create_illustration", "edit_file", "read_file", "show_file"]) }
        if disabled.remove("write_html") != nil { disabled.formUnion(["create_illustration", "edit_file"]) }
        for (old, current) in [("read_html", "read_file"), ("inspect_html", "show_file"),
                               ("show_html", "show_file"), ("inspect_file", "show_file")] {
            if disabled.remove(old) != nil { disabled.insert(current) }
        }
        return disabled == Set(names) ? names : disabled.sorted()
    }

    public struct ToolSelection: Sendable {
        private let supported: Set<String>
        private let initialDisabled: Set<String>
        private let inheritanceOverride: [String]?
        public private(set) var disabledTools: Set<String>

        public init(library: RemoteJSON, supportedTools: [String] = RemoteSessionCreation.tools.map(\.id)) {
            supported = Set(supportedTools).subtracting(RemoteSessionCreation.alwaysEnabledTools).subtracting(["inspect_file"])
            // Missing legacy defaults disable shell; an explicit [] enables all.
            let defaults: [String]
            if case .array(let names) = library["defaultDisabledTools"] {
                defaults = names.compactMap(\.string)
            } else {
                defaults = ["shell"]
            }
            let inherited = Set(defaults)
            let sessionDefaults = Set(RemoteSessionCreation.migratedDisabledTools(defaults))
                .subtracting(RemoteSessionCreation.alwaysEnabledTools)
            initialDisabled = sessionDefaults.intersection(supported)
            disabledTools = initialDisabled
            // Apply legacy opt-outs and keep orchestration enabled without
            // dropping other inherited names, including unavailable tools.
            inheritanceOverride = inherited == sessionDefaults ? nil : sessionDefaults.sorted()
        }

        public func isEnabled(_ name: String) -> Bool {
            let permission = name == "inspect_file" ? "show_file" : name
            return RemoteSessionCreation.alwaysEnabledTools.contains(permission)
                || (supported.contains(permission) && !disabledTools.contains(permission))
        }

        public mutating func setEnabled(_ name: String, _ enabled: Bool) {
            guard supported.contains(name) else { return }
            if enabled { disabledTools.remove(name) }
            else { disabledTools.insert(name) }
        }

        /// Unchanged selections inherit defaults unless migration or orchestration needs an
        /// override. Edited selections contain only supported names; [] is
        /// intentional and must not become null or omission.
        public var creationDisabledTools: [String]? {
            disabledTools == initialDisabled ? inheritanceOverride : disabledTools.sorted()
        }
    }

    public static func initialEffort(model: RemoteJSON, settings: RemoteJSON) -> String {
        let supported = model["efforts"].array.compactMap { $0["id"].string }
        let preferred = settings["effort"].string ?? model["defaultEffort"].string ?? ""
        return supported.contains(preferred) ? preferred : ""
    }

    public static func body(workspace: String?, model: RemoteJSON, effort: String, settings: RemoteJSON,
                            tools: ToolSelection? = nil) -> RemoteJSON {
        var fields: [String: RemoteJSON]
        if case .object(let existing) = settings { fields = existing }
        else { fields = ["systemPrompt": .string(""), "autoApprove": .bool(false)] }
        let supported = model["efforts"].array.contains { $0["id"].string == effort }
        fields["effort"] = supported ? .string(effort) : .null
        var body: [String: RemoteJSON] = ["workspace": workspace.map(RemoteJSON.string) ?? .null, "model": model["id"], "settings": .object(fields)]
        if let disabled = tools?.creationDisabledTools {
            body["disabledTools"] = .array(disabled.map(RemoteJSON.string))
        }
        return .object(body)
    }
}
