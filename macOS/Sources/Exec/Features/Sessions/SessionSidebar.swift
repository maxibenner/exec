import SwiftUI

struct SidebarSessionGroup: Identifiable {
    let session: SessionSummary
    let children: [SessionSummary]
    var id: UUID { session.id }

    @MainActor static func snapshot(_ store: ChatLibrary) -> [Self] {
        // Build the ordered catalog once, not once again for every parent.
        let sessions = store.sessionList
        var children: [UUID: [SessionSummary]] = [:]
        for session in sessions {
            if let parent = session.parent?.sessionId { children[parent, default: []].append(session) }
        }
        return sessions.filter { $0.parent == nil && !store.detachedSessionIDs.contains($0.id) }
            .map { Self(session: $0, children: children[$0.id] ?? []) }
    }
}

// Keep the preview's selected colors consistent across List and NSOutlineView.
enum SidebarSelection {
    #if BLUE_SELECTION_PREVIEW
    static let emphasized = true
    static let outlineFill = NSColor.selectedContentBackgroundColor
    static let fill = Color(nsColor: outlineFill)
    #else
    static let emphasized = false
    static let outlineFill = NSColor.labelColor.withAlphaComponent(0.08)
    static let fill = Color.primary.opacity(0.08)
    #endif
}

struct SessionSidebar: View {
    @Environment(\.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: ChatLibrary
    let open: (UUID) -> Void
    let delete: (SessionSummary) -> Void
    @State private var renamePrompt = SessionRenamePrompt()
    @State private var pressedID: UUID?
    private var rowAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.25) }
    // Match the native macOS 27 sidebar selection while retaining app-owned selection.
    private let selectionShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
    private var groups: [SidebarSessionGroup] { SidebarSessionGroup.snapshot(store) }

    private func pressFeedback(_ id: UUID) -> SidebarPressFeedback {
        SidebarPressFeedback(id: id, enabled: store.canNavigate, pressedID: $pressedID)
    }

    private func activate(_ id: UUID) {
        guard store.canNavigate else { return }
        open(id)
    }

    private func beginRenaming(_ session: SessionSummary) {
        guard store.canRenameSession(session.id),
              let current = store.sessionList.first(where: { $0.id == session.id }) else { return }
        renamePrompt.present(title: current.title) { title in
            store.renameSession(session.id, title: title)
        }
    }

    var body: some View {
        let sessions = groups
        let rootIDs = sessions.map(\.id)
        @Bindable var organizer = store.organizer
        let tree = organizer.outline(sessions)
        let shortcutIDs = tree.shortcuts.map { $0.session.id }
        Group {
            if tree.folders.isEmpty {
                List {
                    ForEach(sessions) { group in
                        sessionRow(group, shortcutIDs: shortcutIDs)
                            #if BLUE_SELECTION_PREVIEW
                            // List snapshots the content, not listRowBackground, for a native move.
                            .background {
                                if store.sidebarSelectionID == group.id {
                                    selectionShape.fill(SidebarSelection.fill)
                                        .padding(.horizontal, -SidebarLayoutMetrics.edgeInset)
                                }
                            }
                            #endif
                            .padding(.vertical, SidebarLayoutMetrics.rowGap / 2)
                    }
                    .onMove { offsets, destination in
                        guard rootIDs == store.sidebarSessions.map(\.id) else { return }
                        store.moveSidebarSessions(from: offsets, to: destination)
                    }
                }
                .listStyle(.sidebar)
                .animation(rowAnimation, value: rootIDs)
            } else {
                FolderRows(tree: tree, store: store) { group in
                    sessionRow(group, shortcutIDs: shortcutIDs)
                }
                .environment(organizer)
            }
        }
        .contentShape(Rectangle())
        .contextMenu { Button("Create Folder…") { organizer.newFolder() } }
        .sheet(item: $organizer.editing) { draft in
            FolderEditor(folder: draft.folder, session: draft.session).environment(organizer)
        }
        .onChange(of: store.sidebarSelectionID) { _, id in
            guard let id else { return }
            organizer.reveal(store.sessionList.first(where: { $0.id == id })?.parent?.sessionId ?? id)
        }
        .focusable(false)
        .background(WindowReference { renamePrompt.window = $0 })
    }

    private func sessionRow(_ group: SidebarSessionGroup, shortcutIDs: [UUID]) -> some View {
        // The native drag image is drawn offscreen. Resolve both label styles in
        // the sidebar's appearance before AppKit snapshots the row.
        let session = group.session
        let selected = store.sidebarSelectionID == session.id
        let emphasized = SidebarSelection.emphasized && selected
        let label = Color(nsColor: .alternateSelectedControlTextColor)
        let titleColor = Color((emphasized ? label : .primary).resolve(in: environment))
        let detailColor = Color((emphasized ? label.opacity(0.85) : .secondary).resolve(in: environment))
        return VStack(alignment: .leading, spacing: 0) {
            SessionRow(session: session, store: store,
                       rename: { beginRenaming(session) }, delete: { delete(session) })
                .modifier(pressFeedback(session.id))
                .onTapGesture { activate(session.id) }
                .accessibilityAction { activate(session.id) }
                .accessibilityAddTraits(selected ? [.isSelected] : [])
                .fixedSize(horizontal: false, vertical: true)
                .modifier(SidebarAnimatedHeight(animation: reduceMotion ? nil : .easeInOut(duration: 0.17)))
                .modifier(SidebarTitleClip())
            // Animate child changes independently so the footer follows the title
            // without a second height animation on the enclosing row.
            VStack(alignment: .leading, spacing: 0) {
                SidebarChildRows(children: group.children, animation: rowAnimation) { child in
                    let childSelected = store.sidebarSelectionID == child.id
                    let highlightChild = SidebarSelection.emphasized && childSelected
                    SessionChildRowContent(child: child, store: store)
                        .foregroundStyle(highlightChild ? label : titleColor, highlightChild ? label : detailColor)
                        // Include the native row gutters in the background, then
                        // cancel that padding so the connector/text do not move.
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                        .modifier(pressFeedback(child.id))
                        .background {
                            selectionShape
                                .fill(childSelected ? SidebarSelection.fill : Color.clear)
                        }
                        .padding(.horizontal, -16)
                        .onTapGesture { activate(child.id) }
                        .accessibilityAction { activate(child.id) }
                        .accessibilityAction(named: "Delete Sub-agent") {
                            if store.canDeleteSession(child.id) { delete(child) }
                        }
                        .accessibilityAddTraits(childSelected ? [.isSelected] : [])
                        .overlay {
                            SessionContextMenu(items: [
                                .action("Delete Sub-agent", enabled: store.canDeleteSession(child.id)) { delete(child) }
                            ])
                        }
                }
                SessionRowMetadata(session: session, shortcut: shortcutIDs.firstIndex(of: session.id).map { $0 + 1 })
                    .padding(.top, 3).padding(.bottom, 5)
                    .contentShape(Rectangle())
                    .modifier(pressFeedback(session.id))
                    .onTapGesture { activate(session.id) }
                    .accessibilityAction { activate(session.id) }
                    .overlay {
                        ParentSessionContextMenu(session: session, store: store,
                            rename: { beginRenaming(session) }, delete: { delete(session) })
                    }
            }
            .fixedSize(horizontal: false, vertical: true)
            .modifier(SidebarAnimatedHeight(animation: rowAnimation))
        }
        .foregroundStyle(titleColor, detailColor)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        // Inset the rows, not the scroll view, so its edge effect spans the sidebar.
        .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
        #if !BLUE_SELECTION_PREVIEW
        .listRowBackground(
            selectionShape
                .fill(selected ? SidebarSelection.fill : Color.clear)
                .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
                .padding(.vertical, SidebarLayoutMetrics.rowGap / 2)
        )
        #endif
        .moveDisabled(!store.canReorderSessions)
    }
}

/// A row-wide Button consumes the mouse tracking List needs for native reordering.
/// Observe the press without replacing the tap or changing the selection background.
struct SidebarPressFeedback: ViewModifier {
    let id: UUID
    let enabled: Bool
    @Binding var pressedID: UUID?

    func body(content: Content) -> some View {
        content
            .opacity(pressedID == id && enabled ? AppColors.plainButtonPressedOpacity : 1)
            .onLongPressGesture(minimumDuration: .infinity, perform: {}, onPressingChanged: { pressing in
                if pressing && enabled { pressedID = id }
                else if pressedID == id { pressedID = nil }
            })
            .onDisappear { if pressedID == id { pressedID = nil } }
    }
}

/// Inside a retained native row, child transitions still need their own update.
private struct SidebarChildRows<Row: View>: View {
    let children: [SessionSummary]
    let animation: Animation?
    private let row: (SessionSummary) -> Row
    @State private var displayed: [SessionSummary]
    @State private var revealed: Set<UUID>

    init(children: [SessionSummary], animation: Animation?, @ViewBuilder row: @escaping (SessionSummary) -> Row) {
        self.children = children
        self.animation = animation
        self.row = row
        // Remounting a recycled family must not replay existing child fades.
        _displayed = State(initialValue: children)
        _revealed = State(initialValue: Set(children.map(\.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(displayed) { child in
                row(child)
                    .modifier(SidebarChildAppearance(visible: revealed.contains(child.id), animation: animation) {
                        revealed.insert(child.id)
                    })
                    .transition(.opacity)
            }
        }
        .onChange(of: children) { _, updated in
            guard displayed != updated else { return }
            let updatedIDs = updated.map(\.id)
            withAnimation(displayed.map(\.id) == updatedIDs ? nil : animation) {
                revealed.formIntersection(updatedIDs)
                displayed = updated
            }
        }
    }
}

/// Content padding stays inside the selection background and native menu overlay.
struct SessionChildRowContent: View {
    let child: SessionSummary
    let store: ChatLibrary

    var body: some View {
        HStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                SessionChildConnector()
                Text(verbatim: child.title).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            Group {
                if store.needsApproval(child.id) {
                    SessionStatusIndicator(symbol: "hand.raised").foregroundStyle(.orange)
                        .accessibilityLabel("Approval required")
                } else if store.needsAttention(child.id) {
                    SessionStatusIndicator(symbol: "exclamationmark.circle").foregroundStyle(.orange)
                } else if store.isSessionWaiting(child.id) {
                    SessionStatusIndicator(symbol: "stopwatch").foregroundStyle(.green)
                        .accessibilityLabel("Waiting")
                } else if store.showsUnreadCompletion(child.id) {
                    UnreadCompletionIndicator()
                }
            }
            // Match the parent's trailing status slot without insetting the row.
            .frame(width: 16)
        }
        .font(.caption2).foregroundStyle(.secondary)
        // Status symbols must not change the child's layout height.
        .frame(height: 22, alignment: .center)
    }
}

private struct SessionChildConnector: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let capHeight = NSFont.preferredFont(forTextStyle: .caption2).capHeight
        let width = capHeight * 0.85
        Path { path in
            path.move(to: CGPoint(x: 0.5, y: 0.5))
            path.addLine(to: CGPoint(x: 0.5, y: capHeight / 2))
            path.addLine(to: CGPoint(x: width - 0.5, y: capHeight / 2))
        }
        .stroke(style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
        .frame(width: width, height: capHeight)
        .alignmentGuide(.firstTextBaseline) { _ in capHeight }
        // Adjust only the drawing by screen pixels, preserving the row's layout.
        .offset(x: 2 / displayScale, y: 1 / displayScale)
        .accessibilityHidden(true)
    }
}

private struct SessionRowMetadata: View {
    @Environment(\.sessionReflow) private var reflow
    let session: SessionSummary
    let shortcut: Int?

    var body: some View {
        // The root shortcut occupies exactly the space used by folder indentation.
        // Keep the workspace anchored as the native cell's leading edge moves.
        let number = shortcut ?? reflow?.shortcut
        let progress = reflow?.nesting ?? 0
        let indent = SidebarLayoutMetrics.folderIndent
        HStack {
            if let workspace = session.workspace, !workspace.isEmpty {
                Text(URL(fileURLWithPath: workspace).lastPathComponent).lineLimit(1).help(workspace)
            } else { Text("—") }
            Spacer(minLength: 4)
            if !session.unreadable {
                Text(session.updatedAt, format: .dateTime.month(.abbreviated).day()).fixedSize()
                    .help(session.updatedAt.formatted(date: .long, time: .shortened))
            }
        }
        #if FOLDER_MOTION_CHECK
        .background(FolderFooterProbe())
        #endif
        .padding(.leading, number == nil ? 0 : (1 - progress) * indent)
        .overlay(alignment: .leading) {
            if let number, progress < 1 {
                Text("⌘\(number)").monospacedDigit().fixedSize()
                    .offset(x: -progress * indent)
                    // Finish fading before the glyphs hit the host's left edge.
                    .opacity(max(0, 1 - 1.5 * progress))
                    .accessibilityHidden(progress > 0)
                    .help("Switch to session (⌘\(number))")
                    .accessibilityLabel("Keyboard shortcut: Command \(number)")
            }
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

private struct SessionStatusIndicator: View {
    var symbol: String? = nil
    private let size: CGFloat = 14

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol).resizable().scaledToFit()
            } else {
                // The native small spinner is 16 pt; a frame alone does not resize it.
                SidebarProgressSpinner().frame(width: 16, height: 16).scaleEffect(size / 16)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct UnreadCompletionIndicator: View {
    var body: some View {
        SessionStatusIndicator(symbol: "exclamationmark.circle")
            .foregroundStyle(AppColors.blue)
            .help("Unread completion")
            .accessibilityLabel("Unread completion")
    }
}

/// Give AppKit the resolved appearance explicitly: SwiftUI's sidebar spinner
/// otherwise retains its light-appearance gray when the surrounding row is dark.
private struct SidebarProgressSpinner: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> NSProgressIndicator {
        let indicator = SmallProgressSpinner(frame: .zero)
        indicator.startAnimation(nil)
        return indicator
    }

    func updateNSView(_ indicator: NSProgressIndicator, context: Context) {
        indicator.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
    }

    static func dismantleNSView(_ indicator: NSProgressIndicator, coordinator: ()) {
        indicator.stopAnimation(nil)
    }
}

/// Reuse parent actions on disjoint title/footer surfaces, never over child rows.
private struct ParentSessionContextMenu: View {
    let session: SessionSummary
    let store: ChatLibrary
    let rename: () -> Void
    let delete: () -> Void

    var body: some View {
        SessionContextMenu(items: [
            .action("Create Folder with Session…", enabled: store.canReorderSessions) { store.organizer.newFolder(with: session.id) },
            .separator,
            .action("Rename…", enabled: store.canRenameSession(session.id), perform: rename),
            .separator,
            .action("Delete Session", enabled: store.canDeleteSession(session.id), perform: delete)
        ])
    }
}

struct SessionRow: View {
    @Environment(\.sessionReflow) private var reflow
    let session: SessionSummary
    let store: ChatLibrary
    private var needsApproval: Bool { store.needsApproval(session.id) }
    private var needsAttention: Bool { store.needsAttention(session.id) }
    let rename: () -> Void
    let delete: () -> Void

    @ViewBuilder private var status: some View {
        if needsApproval {
            SessionStatusIndicator(symbol: "hand.raised").foregroundStyle(.orange)
                .help("Approval required").accessibilityLabel("Approval required")
        } else if needsAttention {
            SessionStatusIndicator(symbol: "exclamationmark.circle").foregroundStyle(.orange)
                .help("Conversation needs attention").accessibilityLabel("Conversation needs attention")
        } else if store.isSessionWaiting(session.id) {
            SessionStatusIndicator(symbol: "stopwatch").foregroundStyle(.green)
                .accessibilityLabel("Waiting")
        } else if store.isSessionResponding(session.id) {
            SessionStatusIndicator().accessibilityLabel("Running")
        } else if !session.unreadable && store.showsUnreadCompletion(session.id) {
            UnreadCompletionIndicator()
        }
    }

    @ViewBuilder private var title: some View {
        let text = Text(verbatim: session.title).font(.body.weight(.regular)).lineLimit(2)
        if let reflow, reflow.root != reflow.nested, reflow.nesting > 0, reflow.nesting < 1 {
            // Lay out both line breaks at their actual endpoint widths. Only the
            // title dissolves; subagents and metadata move together below it.
            let progress = reflow.nesting
            // Dissolve the second line before the footer reaches it, rather
            // than shearing through glyphs with the interpolated title frame.
            let wrappedOpacity = min(1, max(0, (progress - 0.45) / 0.55))
            text.fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, (1 - progress) * SidebarLayoutMetrics.folderIndent)
                .opacity(wrappedOpacity)
                .padding(.bottom, reflow.height - reflow.nested)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .topLeading) {
                    text.fixedSize(horizontal: false, vertical: true)
                        .padding(.trailing, -progress * SidebarLayoutMetrics.folderIndent)
                        .opacity(1 - wrappedOpacity)
                        .accessibilityHidden(true)
                }
        } else {
            text
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            title.frame(maxWidth: .infinity, alignment: .leading)
            // Reserve horizontal space only. Indicators may overflow vertically,
            // but must never increase a single-line title's layout height.
            Color.clear.frame(width: 16, height: 0)
                .overlay { status }
        }
        .padding(.top, 5)
        .padding(.bottom, 4)
        .contentShape(Rectangle())
        .overlay {
            ParentSessionContextMenu(session: session, store: store, rename: rename, delete: delete)
        }
        .accessibilityAction(named: "Rename Conversation") { if store.canRenameSession(session.id) { rename() } }
        .accessibilityAction(named: "Delete Session") { if store.canDeleteSession(session.id) { delete() } }
    }
}
