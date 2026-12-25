import AppKit
import SwiftUI

struct ToolApprovalView: View {
    let approval: ToolApprovalState.Approval
    let executor: ToolApprovalState
    var canResolve: () -> Bool = { true }
    @State private var confirmTerminal = false
    private let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(approval.kind == .screenshot ? "Allow screen recording?" : approval.kind == .shell ? "Run shell command?" : approval.kind == .edit ? "Apply file edit?" : "Approve tool action?").font(.headline)
                if let path = approval.filePath {
                    Text(verbatim: path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(path)
                }
            }
            preview
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { Spacer(); actions }
                VStack(alignment: .trailing, spacing: 8) { actions }.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .alert("Allow Terminal without asking?", isPresented: $confirmTerminal) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Terminal", role: .destructive) {
                if canResolve() { executor.resolveApproval(id: approval.id, decision: .allowForSession) }
            }
        } message: {
            Text("Commands can modify or delete files and access sensitive information without further approval.")
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay { shape.strokeBorder(Color(nsColor: .separatorColor)).allowsHitTesting(false) }
        .frame(maxWidth: 820)
        .padding(.horizontal, 20).padding(.top, 8)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var actions: some View {
        action(.alwaysDeny).buttonStyle(.bordered)
        action(.allowForSession).buttonStyle(.bordered)
        // Approval must be explicit, never the default Return action.
        action(.allowOnce).buttonStyle(.borderedProminent)
    }

    private func action(_ decision: ToolApprovalState.Decision) -> some View {
        Button(decision.rawValue) {
            guard canResolve() else { return }
            if decision == .allowForSession && approval.kind == .shell { confirmTerminal = true }
            else { executor.resolveApproval(id: approval.id, decision: decision) }
        }
        .fixedSize()
    }

    private var showsPreparedDiff: Bool {
        // Hide patch headers only when the target path is available in the title.
        approval.kind == .edit && approval.filePath != nil && approval.content.hasPrefix("--- ")
    }

    private var preview: some View {
        Group {
            if showsPreparedDiff {
                DiffView(source: approval.content, isApprovalPreview: true)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    ToolPlainText(text: approval.content)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(10)
                }
                .defaultScrollAnchor(.topLeading)
                .frame(height: plainPreviewHeight)
            }
        }
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var plainPreviewHeight: CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let lines = approval.content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        return min(approval.kind == .edit ? 220 : 120, max(60, CGFloat(lines) * lineHeight + 20))
    }
}
