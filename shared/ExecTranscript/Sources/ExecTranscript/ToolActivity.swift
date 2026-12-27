import Foundation

/// Display-only status for the thinking indicator. Never use a command, prompt, or other payload as a fallback.
public enum ToolActivity {
    public static func label(name: String, description: String?, target: String? = nil, mode: String? = nil) -> String {
        switch ToolDisplayMetadata.displayName(for: name, mode: mode) {
        case "shell":
            if let description, description.utf8.count <= 1024 {
                let text = description.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }.joined(separator: " ")
                if !text.isEmpty { return String(text.prefix(160)) }
            }
            return "Running shell command"
        case "generate_image": return "Generating image"
        case "annotate_screen": return "Annotating screen"
        case "take_screenshot": return target == "list_windows" ? "Listing windows" : "Taking screenshot"
        case "read_file": return "Reading file"
        case "edit_file": return "Editing file"
        case "list_files": return "Listing files"
        case "search_text": return "Searching files"
        case "web_search": return "Searching the web"
        case "fetch_content": return "Reading web page"
        case "inspect_file": return "Inspecting file"
        case "inspect_media": return "Inspecting media"
        case "show_file": return "Showing file"
        case "delegate": return "Working with sub-agents"
        case "compact": return "Compacting history"
        case "wait": return "Waiting"
        default: return "Using a tool"
        }
    }
}
