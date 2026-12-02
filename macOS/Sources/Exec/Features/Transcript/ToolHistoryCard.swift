import SwiftUI
import ExecTranscript

struct ToolRunPill: View {
    let count: Int
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(count == 1 ? "Ran 1 tool" : "Ran \(count) tools")
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .imageScale(.small).accessibilityHidden(true)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.quaternary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// The same disclosure and selectable detail surfaces as individual tool rows.
/// Inline media belongs solely to the original, typed publication row.
struct ToolHistoryCard: View {
    let call: ToolCall
    let message: Message
    let state: TranscriptState
    let cardID: UUID
    let roundsTop: Bool
    let roundsBottom: Bool
    @State private var expanded: Bool?

    private var result: ToolResult? { message.toolResult }
    private var isRunning: Bool { message.status == .streaming || result?.outcome == "running" }
    private var isExpanded: Bool { expanded ?? state.expanded[cardID] ?? (result?.edit != nil) }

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
            guard let read = ReadFileSummary(result), read.lines != nil else { return nil }
            path = read.path
        case "edit_file":
            path = result.edit?.path
        default:
            return nil
        }
        // Session-scoped files are not children of the selected workspace.
        guard let path, presentation.summary == path, let target = ToolFileTarget(path: path) else { return nil }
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

    var body: some View {
        let presentation = ToolPresentation(call: call, result: result)
        let isFileRead = call.name == "read_file" && presentation.output.hasPrefix("Revision: ")
        let showsCode = result?.edit != nil || isFileRead
        return ToolCard(presentation: presentation, isExpanded: Binding(get: { isExpanded }, set: { value in
            state.followsLatest = false
            state.expanded[cardID] = value
            expanded = value
        }), awaitingApproval: message.pendingTool?.isAwaitingApproval == true, isRunning: isRunning,
        roundsTop: roundsTop, roundsBottom: roundsBottom, headerLink: headerLink(presentation: presentation)) {
            VStack(alignment: .leading, spacing: 12) {
                if call.name == "edit_file", let edit = result?.edit {
                    DiffView(source: edit.diff)
                } else {
                    ForEach(presentation.inputs.indices, id: \.self) { index in
                        let field = presentation.inputs[index]
                        ToolTextSection(title: field.title, text: field.text)
                    }
                    if call.name == "web_search", let search = result?.webSearch {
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

private struct ToolTextSection: View {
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
