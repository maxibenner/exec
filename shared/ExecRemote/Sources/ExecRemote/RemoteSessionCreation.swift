#if canImport(ExecTranscript)
import ExecTranscript
#endif

/// Provider-neutral options, copied into per-session settings without modifying
/// the host's shared defaults.
public enum RemoteSessionCreation {
    public typealias Tool = ToolDisplayMetadata

    /// Underlying wire names for availability queries, not permission rows.
    public static let tools: [Tool] = ToolCapability.allCases.flatMap(\.tools).map { ToolDisplayMetadata(name: $0) }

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

    static let alwaysEnabledTools: Set<String> = ["delegate", "wait", "annotate_screen"]

    /// Inspection and publication share the Show File permission.
    public static func normalizedDisabledTools(_ names: [String]) -> [String] {
        guard names.contains("inspect_file") else { return names }
        return Set(names.map { $0 == "inspect_file" ? "show_file" : $0 }).sorted()
    }

    public struct ToolSelection: Sendable {
        private let supported: Set<String>
        public let defaults: ToolPermissions
        public var permissions: ToolPermissions
        public var disabledTools: Set<String> { permissions.disabled.intersection(supported) }

        private let inheritanceOverride: [String]?
        private let explicitAsk: Bool
        private let askWhenEnabled: Set<String>

        public init(library: RemoteJSON, supportedTools: [String] = RemoteSessionCreation.tools.map(\.id)) {
            supported = Set(supportedTools).subtracting(RemoteSessionCreation.alwaysEnabledTools).subtracting(["inspect_file"])
            // Missing legacy defaults disable shell; an explicit [] enables all.
            let inherited = library["defaultDisabledTools"].toolNames ?? ["shell"]
            let ask = library["defaultAskTools"].toolNames
            explicitAsk = ask != nil
            askWhenEnabled = ToolPermissions(disabled: [], ask: ask, autoApprove: library["settings"]["autoApprove"].bool).ask
            defaults = ToolPermissions(disabled: inherited, ask: askWhenEnabled, autoApprove: false)
            permissions = defaults
            // Normalize inspection and keep hidden tools enabled without dropping
            // other inherited names, including unavailable tools.
            inheritanceOverride = inherited == defaults.disabled ? nil : defaults.disabled.sorted()
        }

        public func isEnabled(_ name: String) -> Bool {
            let permission = name == "inspect_file" ? "show_file" : name
            return RemoteSessionCreation.alwaysEnabledTools.contains(permission)
                || (supported.contains(permission) && !disabledTools.contains(permission))
        }

        public mutating func setEnabled(_ name: String, _ enabled: Bool) {
            guard supported.contains(name), enabled != isEnabled(name) else { return }
            // Legacy Boolean callers enable a tool, not unconditional execution.
            var disabled = permissions.disabled
            var ask = permissions.ask
            if enabled {
                disabled.remove(name)
                if askWhenEnabled.contains(name) { ask.insert(name) }
            } else {
                disabled.insert(name)
            }
            permissions = ToolPermissions(disabled: disabled, ask: ask, autoApprove: false)
        }

        /// Disabled names keep the existing inheritance contract. Ask must be
        /// explicit after edits (even []) so legacy autoApprove cannot undo them.
        public var creationDisabledTools: [String]? {
            disabledTools == defaults.disabled.intersection(supported) ? inheritanceOverride : disabledTools.sorted()
        }

        public var creationAskTools: [String]? {
            explicitAsk || permissions != defaults ? permissions.ask.sorted() : nil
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
        if let ask = tools?.creationAskTools {
            body["askTools"] = .array(ask.map(RemoteJSON.string))
        }
        return .object(body)
    }
}
