import SwiftUI
import ExecTranscript

/// A collapsible tool card within a transcript run. Publications have separate rows.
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
    private var isExpanded: Bool { expanded ?? Self.isExpanded(cardID: cardID, result: result, state: state) }

    static func isExpanded(cardID: UUID, result: ToolResult?, state: TranscriptState) -> Bool {
        state.expanded[cardID] ?? (result?.edit != nil)
    }

    private func headerLink(presentation: ToolPresentation) -> ToolHeaderLink? {
        guard !isRunning else { return nil }
        if call.name == "fetch_content", let address = presentation.summary, let url = WebLink.url(from: address) {
            return ToolHeaderLink(text: address, color: AppColors.systemAccent, url: url)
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
        return ToolHeaderLink(prefix: target.directory, text: target.filename, color: AppColors.systemAccent) {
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
                        .toolInvestigationSurface("diff")
                } else {
                    ForEach(presentation.inputs, id: \.title) { field in
                        ToolTextSection(title: field.title, text: field.text)
                            .toolInvestigationSurface("input.\(field.title)")
                    }
                    if call.name == "web_search", let search = result?.webSearch {
                        WebSearchView(result: search)
                    } else if call.name == "delegate", let result {
                        ToolSection(title: presentation.outputTitle) {
                            MarkdownView(source: result.text.isEmpty ? "No output" : result.text,
                                         cache: state.markdown)
                                .toolInvestigationSurface("output")
                        }
                    } else if isFileRead {
                        DiffView(source: presentation.output, isFileRead: true)
                            .toolInvestigationSurface("file")
                    } else if isExpanded, call.name == "take_screenshot", message.status == .complete,
                              result?.outcome == "completed", let attachment = result?.screenshot,
                              let preview = ChatImagePreview(published: attachment, label: "Captured screenshot") {
                        ToolImageView(preview: preview)
                    } else if result != nil, presentation.showsOutput {
                        ToolTextSection(title: presentation.outputTitle, text: presentation.output, emptyText: "No output")
                            .toolInvestigationSurface("output")
                    } else if let detail = presentation.detail {
                        ToolTextSection(title: "Result", text: detail)
                            .toolInvestigationSurface("detail")
                    }
                }
            }
            .padding(.leading, isFileRead ? DiffCodeSurface.codeInset : 12)
            .padding(.trailing, showsCode ? 0 : 12)
            .padding(.bottom, 12)
        }
    }
}

extension View {
    /// A card contains independent text documents whose UTF-16 ranges can overlap.
    /// Rebuild the same keys when a disclosure or a virtual row remounts.
    func toolInvestigationSurface(_ key: String) -> some View {
        transformEnvironment(\.investigationScope) { scope in
            guard let owner = scope else { return }
            scope = InvestigationScope(controller: owner.controller, messageID: owner.messageID, surface: "tool.\(key)")
        }
    }
}

private struct ToolTextSection: View {
    let title: String?
    let text: String
    var emptyText = "(empty)"

    var body: some View {
        ToolSection(title: title) {
            ToolPlainText(text: text.isEmpty ? emptyText : text)
        }
    }
}

/// Shared read-only surface for tool fields and plain approval previews.
struct ToolPlainText: View {
    let text: String

    var body: some View {
        LinkedText(text: NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            .foregroundColor: NSColor.labelColor
        ]))
    }
}
