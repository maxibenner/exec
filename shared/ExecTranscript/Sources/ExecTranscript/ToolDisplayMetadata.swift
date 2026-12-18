/// Shared display metadata, not a source of runtime capabilities or approval policy.
/// Selector labels stay distinct from the shorter, sometimes dynamic transcript titles.
public struct ToolDisplayMetadata: Equatable, Identifiable, Sendable {
    public let name: String
    public let label: String
    public let icon: String
    public let transcriptTitle: String
    public var id: String { name }

    public enum TranscriptStyle: Sendable { case action, activityOnly, publication }

    /// Successful calls only. Failure and approval visibility never depend on this style.
    public func transcriptStyle(target: String?, resultType: String? = nil) -> TranscriptStyle {
        switch name {
        case "annotate_screen", "list_files", "inspect_file", "inspect_html", "create_illustration", "wait": .activityOnly
        case "take_screenshot" where target == "list_windows" || resultType == "windows": .activityOnly
        case "show_file", "show_html", "show_visual", "generate_image": .publication
        default: .action
        }
    }

    /// Unknown tools keep their exact wire name visible without inventing a label.
    public init(name: String) {
        self = Self.all.first { $0.name == name }
            ?? Self.nonselectable.first { $0.name == name }
            ?? Self(name: name, label: name, icon: "wrench")
    }

    // Historical calls and private inspection have metadata, but no settings control.
    private static let nonselectable: [Self] = [
        .init(name: "compact", label: "Compact history", icon: "arrow.down.right.and.arrow.up.left"),
        .init(name: "inspect_file", label: "Inspect File", icon: "magnifyingglass"),
        .init(name: "write_html", label: "Write HTML draft", icon: "square.and.pencil"),
        .init(name: "read_html", label: "Read HTML draft", icon: "doc.text"),
        .init(name: "inspect_html", label: "Inspect HTML preview", icon: "magnifyingglass"),
        .init(name: "show_html", label: "Show HTML", icon: "rectangle.on.rectangle"),
        .init(name: "attach_image", label: "Attach image", icon: "photo"),
        .init(name: "show_visual", label: "Show visualization", icon: "chart.xyaxis.line", transcriptTitle: "Visualization")
    ]

    private init(name: String, label: String, icon: String, transcriptTitle: String? = nil) {
        self.name = name
        self.label = label
        self.icon = icon
        self.transcriptTitle = transcriptTitle ?? label
    }

    /// Preserve the existing client selector order. Availability remains host-owned.
    public static let all: [ToolDisplayMetadata] = [
        .init(name: "list_files", label: "List files", icon: "folder", transcriptTitle: "List"),
        .init(name: "read_file", label: "Read file", icon: "doc.text", transcriptTitle: "Read"),
        .init(name: "inspect_media", label: "Inspect media", icon: "photo.on.rectangle"),
        .init(name: "search_text", label: "Search text", icon: "magnifyingglass", transcriptTitle: "Search"),
        .init(name: "edit_file", label: "Edit file", icon: "pencil", transcriptTitle: "Edit"),
        .init(name: "shell", label: "Run shell command", icon: "terminal", transcriptTitle: "Shell"),
        .init(name: "web_search", label: "Search the web", icon: "globe", transcriptTitle: "Web search"),
        .init(name: "fetch_content", label: "Fetch web page", icon: "doc.text", transcriptTitle: "Fetch page"),
        .init(name: "generate_image", label: "Generate image", icon: "photo"),
        .init(name: "create_illustration", label: "Create Illustration", icon: "chart.xyaxis.line"),
        .init(name: "show_file", label: "Show File", icon: "rectangle.on.rectangle"),
        .init(name: "take_screenshot", label: "Take screenshot", icon: "camera", transcriptTitle: "Screenshot"),
        .init(name: "annotate_screen", label: "Annotate screen", icon: "pencil.tip"),
        .init(name: "delegate", label: "Delegate to sub-agents", icon: "person.2", transcriptTitle: "Sub-agent"),
        .init(name: "wait", label: "Wait", icon: "stopwatch")
    ]
}
