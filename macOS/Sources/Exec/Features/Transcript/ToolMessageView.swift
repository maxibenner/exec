import SwiftUI
#if canImport(ExecTranscript)
import ExecTranscript
typealias ToolCard<Content: View> = ExecTranscript.ToolCard<Content>
typealias ToolCallHeader = ExecTranscript.ToolCallHeader
#endif

// Disclosure state belongs to the conversation, not to a recycled row host.
struct ToolMessageView: View {
    let call: ToolCall
    let result: ToolResult?
    let isAwaitingApproval: Bool
    let isRunning: Bool
    let state: TranscriptState
    let messageID: UUID
    let roundsTop: Bool
    let roundsBottom: Bool
    private let visual: TranscriptVisual?
    @AppStorage(ToolDisplayPreferences.descriptiveShellTitlesKey) private var descriptiveShellTitles = false
    @State private var expanded: Bool?

    init(call: ToolCall, result: ToolResult?, isAwaitingApproval: Bool, isActive: Bool = false,
         state: TranscriptState, messageID: UUID, roundsTop: Bool = true, roundsBottom: Bool = true) {
        self.call = call
        self.result = result
        self.isAwaitingApproval = isAwaitingApproval
        isRunning = isActive || result?.outcome == "running" || (result == nil && !isAwaitingApproval)
        self.state = state
        self.messageID = messageID
        self.roundsTop = roundsTop
        self.roundsBottom = roundsBottom
        if !isRunning, !isAwaitingApproval, let result, result.outcome == "completed", let widget = result.visual {
            visual = state.visual(for: messageID, widget: widget)
        } else {
            visual = nil
        }
        _expanded = State(initialValue: state.expanded[messageID])
    }

    var isExpanded: Bool {
        expanded ?? (result?.edit != nil || result?.generatedImage != nil || visual != nil)
    }

    var body: some View {
        if call.name == "compact", call.id.hasPrefix("compaction:") {
            CompactionMessageView(status: isRunning ? .streaming : .complete)
        } else if call.name == "show_file", !isRunning, result?.outcome == "completed", let visual {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: visual.widget.title).font(.headline)
                visualPreview(visual)
            }
        } else if call.name == "show_file", !isRunning, result?.outcome == "completed", let shown = result?.shownImage {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: shown.title).font(.headline)
                if let attachment = shown.attachment, let preview = ChatImagePreview(published: attachment, label: shown.title) {
                    ToolImageView(preview: preview, maxHeight: CGFloat(shown.preferredHeight)).accessibilityHint(Text(verbatim: shown.summary))
                } else {
                    Text(verbatim: shown.summary)
                }
            }
        } else {
            card
        }
    }

    private func headerLink(presentation: ToolPresentation) -> ToolHeaderLink? {
        guard !isRunning else { return nil }
        if call.name == "fetch_content", let address = presentation.summary, let url = WebLink.url(from: address) {
            return ToolHeaderLink(text: address, color: AppColors.blue, url: url)
        }
        guard let result, let root = state.workspaceRoot else { return nil }
        let path: String?
        switch call.name {
        case "read_file":
            // Successful reads contain the revision envelope followed by numbered lines.
            guard ReadFileSummary(result)?.lines != nil else { return nil }
            path = presentation.summary
        case "edit_file":
            path = result.edit?.path
        default:
            return nil
        }
        guard let path, let target = ToolFileTarget(path: path) else { return nil }
        return ToolHeaderLink(prefix: target.directory, text: target.filename, color: AppColors.blue) {
            let workspace = NSWorkspace.shared
            switch target.openAction(in: root) {
            case .defaultApp(let file):
                if !workspace.open(file) { NSSound.beep() }
            case .textEditor(let file):
                // The file's own default app might run it. Ask for the plain-text handler instead.
                guard let editor = workspace.urlForApplication(toOpen: .plainText) else {
                    NSSound.beep()
                    return
                }
                workspace.open([file], withApplicationAt: editor, configuration: .init()) { @Sendable _, error in
                    if error != nil { DispatchQueue.main.async { NSSound.beep() } }
                }
            case nil:
                NSSound.beep()
            }
        }
    }

    private func visualPreview(_ visual: TranscriptVisual) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            TranscriptVisualMount(visual: visual)
                .frame(maxWidth: .infinity)
                .frame(height: visual.inlineHeight)
                .clipShape(.rect(cornerRadius: ChatImageAppearance.cornerRadius))
            Button {
                if let size = visual.preferredExpandedSize { state.showVisual(visual, size: size) }
            } label: {
                Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderless).controlSize(.small)
            .disabled(visual.contentSize == nil)
            .accessibilityLabel(Text("Expand \(visual.widget.title)"))
        }
    }

    private var card: some View {
        let presentation = ToolPresentation(call: call, result: result, descriptiveShellTitles: descriptiveShellTitles)
        let isFileRead = call.name == "read_file" && presentation.output.hasPrefix("Revision: ")
        let showsCode = result?.edit != nil || isFileRead
        return ToolCard(presentation: presentation, isExpanded: Binding(get: { isExpanded }, set: { value in
            state.followsLatest = false
            state.expanded[messageID] = value
            expanded = value
        }), isRunning: isRunning, roundsTop: roundsTop, roundsBottom: roundsBottom, headerLink: headerLink(presentation: presentation)) {
            VStack(alignment: .leading, spacing: 12) {
                if let visual {
                    visualPreview(visual)
                } else if let generated = result?.generatedImage {
                    ForEach(presentation.inputs.indices, id: \.self) { index in
                        let field = presentation.inputs[index]
                        ToolTextSection(title: field.title, text: field.text)
                    }
                    ToolSection(title: "Generated image") {
                        GeneratedImageView(attachment: generated)
                    }
                } else if let screenshot = result?.screenshot, let image = NSImage(data: screenshot.data) {
                    ToolImageView(preview: ChatImagePreview(attachment: screenshot, image: image, label: "Captured screenshot"))
                } else if let edit = result?.edit {
                    DiffView(source: edit.diff)
                } else {
                    ForEach(presentation.inputs.indices, id: \.self) { index in
                        let field = presentation.inputs[index]
                        ToolTextSection(title: field.title, text: field.text)
                    }
                    if let search = result?.webSearch {
                        WebSearchView(result: search)
                    } else if call.name == "delegate", result != nil {
                        ToolSection(title: presentation.outputTitle) {
                            MarkdownView(source: presentation.output.isEmpty ? "No output" : presentation.output,
                                         cache: state.markdown)
                        }
                    } else if isFileRead {
                        DiffView(source: presentation.output, isFileRead: true)
                    } else if result != nil, presentation.showsOutput {
                        ToolTextSection(title: presentation.outputTitle, text: presentation.output, emptyText: "No output")
                    }
                }
            }
            .padding(.leading, isFileRead ? DiffCodeSurface.codeInset : 12)
            .padding(.trailing, showsCode ? 0 : 12)
            .padding(.bottom, 12)
        }
    }
}

struct ToolSection<Content: View>: View {
    let title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title {
                Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ToolTextSection: View {
    let title: String?
    let text: String
    var emptyText = "(empty)"

    var body: some View {
        ToolSection(title: title) {
            LinkedText(text: NSAttributedString(
                string: text.isEmpty ? emptyText : text,
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                    .foregroundColor: NSColor.labelColor
                ]
            ))
        }
    }
}
