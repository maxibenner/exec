import Foundation

/// Display-only status for the thinking indicator. Never use a command, prompt, or other payload as a fallback.
public struct ToolActivity: Equatable, Sendable {
    public let label: String
    public let symbol: String

    public init(name: String, description: String? = nil, target: String? = nil) {
        label = Self.label(name: name, description: description, target: target)
        symbol = ToolDisplayMetadata(name: name).icon
    }

    /// Before execution, only an explicitly identified illustration draft replaces generic reasoning.
    public init?(generatingToolArguments: Bool, generatingIllustration: Bool) {
        guard generatingToolArguments && generatingIllustration else { return nil }
        self.init(name: "create_illustration")
    }

    public static func argumentGenerationLabel(generatingToolArguments: Bool, generatingIllustration: Bool) -> String? {
        Self(generatingToolArguments: generatingToolArguments, generatingIllustration: generatingIllustration)?.label
    }

    public static func label(name: String, description: String?, target: String? = nil) -> String {
        switch name {
        case "create_illustration": return "Creating illustration"
        case "shell":
            if let description, description.utf8.count <= 1024 {
                let text = description.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }.joined(separator: " ")
                if !text.isEmpty { return String(text.prefix(160)) }
            }
            return "Running shell command"
        case "generate_image": return "Generating image"
        case "take_screenshot": return target == "list_windows" ? "Listing windows" : "Taking screenshot"
        case "read_file", "read_html": return "Reading file"
        case "edit_file", "write_html": return "Editing file"
        case "list_files": return "Listing files"
        case "search_text": return "Searching files"
        case "web_search": return "Searching the web"
        case "fetch_content": return "Reading web page"
        case "inspect_file", "inspect_html": return "Inspecting file"
        case "show_file", "show_html", "show_visual": return "Showing file"
        case "delegate": return "Working with sub-agents"
        case "compact": return "Compacting history"
        case "wait": return "Waiting"
        default: return "Using a tool"
        }
    }
}
