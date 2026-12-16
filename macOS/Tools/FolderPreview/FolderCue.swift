import SwiftUI

enum FolderCue: String, CaseIterable {
    case current = "Current", guide = "Guide", indent = "Indent", branches = "Branches", tint = "Tint", dots = "Dots"

    var caption: String {
        switch self {
        case .current: "Current layout · 8 pt of extra indentation."
        case .guide: "A fine line connects the folder’s sessions without narrowing titles."
        case .indent: "Session titles align with the folder name instead of the icon."
        case .branches: "A short branch points to each title and stops at the last session."
        case .tint: "A faint background groups all sessions in a folder."
        case .dots: "A small accent dot marks each nested session."
        }
    }
}

extension EnvironmentValues {
    @Entry var folderCue: FolderCue = .current
}

struct FolderCuePicker: View {
    @Binding var cue: FolderCue

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Folder membership").font(.headline)
            Picker("Folder membership", selection: $cue) {
                ForEach(FolderCue.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
            Text(cue.caption).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(24)
        .padding(.top, 44)
    }
}

struct FolderCueStyle: ViewModifier {
    let cue: FolderCue
    let id: UUID
    let parent: UUID?
    let tree: OutlineTree

    func body(content: Content) -> some View {
        if let parent, let siblings = tree.children[parent], cue != .current {
            content
                .padding(.leading, cue == .indent ? 16 : (cue == .branches ? 6 : 0))
                .background {
                    // Extend through the host's horizontal and vertical cell insets.
                    decoration(first: siblings.first == id, last: siblings.last == id)
                        .padding(.horizontal, -SidebarLayoutMetrics.edgeInset)
                        .padding(.vertical, -4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else {
            content
        }
    }

    @ViewBuilder private func decoration(first: Bool, last: Bool) -> some View {
        switch cue {
        case .current, .indent: EmptyView()
        case .tint:
            UnevenRoundedRectangle(topLeadingRadius: first ? 8 : 0, bottomLeadingRadius: last ? 8 : 0,
                                   bottomTrailingRadius: last ? 8 : 0, topTrailingRadius: first ? 8 : 0)
                .fill(Color.accentColor.opacity(0.055))
        case .dots:
            Circle().fill(Color.accentColor.opacity(0.55)).frame(width: 4, height: 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .offset(x: 1, y: 16)
        case .guide, .branches:
            Canvas { context, size in
                var line = Path()
                let branch = cue == .branches
                line.move(to: CGPoint(x: 2.5, y: first ? 4 : 0))
                line.addLine(to: CGPoint(x: 2.5, y: last ? (branch ? 18 : size.height - 6) : size.height))
                if branch {
                    line.move(to: CGPoint(x: 2.5, y: 18))
                    line.addLine(to: CGPoint(x: 10, y: 18))
                }
                context.stroke(line, with: .color(.primary.opacity(0.21)), lineWidth: 1)
            }
        }
    }
}
