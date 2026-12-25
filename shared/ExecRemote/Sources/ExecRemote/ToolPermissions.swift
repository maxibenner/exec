public enum ToolCapability: String, CaseIterable, Identifiable, Sendable {
    case readFiles, editFiles, web, previews, images, screen, terminal

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .readFiles: "Read files"
        case .editFiles: "Edit files"
        case .web: "Browse the web"
        case .previews: "Live previews"
        case .images: "Generate images"
        case .screen: "Screen recording"
        case .terminal: "Terminal"
        }
    }

    public var icon: String {
        switch self {
        case .readFiles: "doc.text"
        case .editFiles: "pencil"
        case .web: "globe"
        case .previews: "safari"
        case .images: "photo"
        case .screen: "record.circle"
        case .terminal: "terminal"
        }
    }

    public var tools: [String] {
        switch self {
        case .readFiles: ["list_files", "read_file", "search_text", "inspect_media"]
        case .editFiles: ["edit_file"]
        case .web: ["web_search", "fetch_content"]
        case .previews: ["show_file"]
        case .images: ["generate_image"]
        case .screen: ["take_screenshot"]
        case .terminal: ["shell"]
        }
    }
}

public enum ToolPermission: String, CaseIterable, Sendable {
    case off, ask, allow

    public var label: String {
        switch self {
        case .off: "Off"
        case .ask: "Ask"
        case .allow: "Allow"
        }
    }
}

public enum PermissionPreset: String, CaseIterable, Sendable {
    case readOnly, standard, autonomous

    public var label: String {
        switch self {
        case .readOnly: "Read only"
        case .standard: "Standard"
        case .autonomous: "Autonomous"
        }
    }
}

public struct ToolPermissions: Equatable, Sendable {
    public private(set) var disabled: Set<String>
    public private(set) var ask: Set<String>

    public init(disabled: Set<String>, ask: Set<String>?, autoApprove: Bool) {
        let legacy: Set<String> = autoApprove ? [] : ["edit_file", "take_screenshot", "generate_image", "shell"]
        self.disabled = Self.normalized(disabled)
        self.ask = Self.normalized(ask ?? legacy).subtracting(self.disabled)
    }

    private static func normalized(_ names: Set<String>) -> Set<String> {
        Set(RemoteSessionCreation.normalizedDisabledTools(Array(names)))
            .subtracting(RemoteSessionCreation.alwaysEnabledTools)
    }

    public init(_ preset: PermissionPreset) {
        disabled = ["shell"]
        ask = []
        switch preset {
        case .readOnly: disabled.formUnion(["edit_file", "show_file", "generate_image", "take_screenshot"])
        case .standard: ask = ["edit_file", "show_file", "generate_image", "take_screenshot"]
        case .autonomous: ask = ["take_screenshot"]
        }
    }

    public var preset: PermissionPreset? {
        PermissionPreset.allCases.first { self == ToolPermissions($0) }
    }

    /// Grouped tools can have different permissions in existing sessions.
    /// Reading a row never rewrites those settings; only editing that row does.
    public func isMixed(_ capability: ToolCapability) -> Bool {
        let value = self[capability]
        return capability.tools.contains { permission(for: $0) != value }
    }

    private func permission(for tool: String) -> ToolPermission {
        disabled.contains(tool) ? .off : ask.contains(tool) ? .ask : .allow
    }

    public subscript(_ capability: ToolCapability) -> ToolPermission {
        get {
            if !disabled.isDisjoint(with: capability.tools) { return .off }
            if !ask.isDisjoint(with: capability.tools) { return .ask }
            return .allow
        }
        set {
            disabled.subtract(capability.tools)
            ask.subtract(capability.tools)
            switch newValue {
            case .off: disabled.formUnion(capability.tools)
            case .ask: ask.formUnion(capability.tools)
            case .allow: break
            }
        }
    }
}

extension RemoteJSON {
    var toolNames: Set<String>? {
        guard case .array(let names) = self else { return nil }
        return Set(names.compactMap(\.string))
    }
}

extension ToolPermissions {
    public init(snapshot: RemoteJSON) {
        let metadata = snapshot["metadata"]
        self.init(disabled: metadata["disabledTools"].toolNames ?? [], ask: metadata["askTools"].toolNames,
                  autoApprove: snapshot["configuration"]["settings"]["autoApprove"].bool)
    }

    public var patch: RemoteJSON {
        .object(["disabledTools": .array(disabled.sorted().map(RemoteJSON.string)),
                 "askTools": .array(ask.sorted().map(RemoteJSON.string))])
    }
}

extension ToolPermissions {
    /// Replace only visible capabilities. A newer client may own other permissions.
    public func restoring(_ defaults: ToolPermissions) -> Self {
        replacing(ToolCapability.allCases.flatMap(\.tools), with: defaults)
    }

    public func replacing(_ names: [String], with other: Self) -> Self {
        Self(disabled: disabled.subtracting(names).union(other.disabled.intersection(names)),
             ask: ask.subtracting(names).union(other.ask.intersection(names)), autoApprove: false)
    }
}
