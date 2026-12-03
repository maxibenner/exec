import SwiftUI
import UniformTypeIdentifiers

// Extend the row tint into the native gutters without moving the text.
private struct SidebarRowHighlight: View {
    static let gutter: CGFloat = 16

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08))
    }
}

private struct SidebarSessionGroup: Identifiable {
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

struct SessionSidebar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: ChatLibrary
    let open: (UUID) -> Void
    let delete: (SessionSummary) -> Void
    @State private var renamePrompt = SessionRenamePrompt()
    @State private var sessionDrag = SidebarSessionDrag()
    @State private var landing: Landing?

    // A second no-op drop on the same row starts a fresh fade.
    private struct Landing: Equatable {
        let id: UUID
        let token = UUID()
    }

    private func acceptMove(_ id: UUID, _ offsets: IndexSet, _ destination: Int) {
        guard store.canReorderSessions, let source = offsets.first else { return }
        if !reduceMotion && store.sidebarSelectionID != id {
            landing = Landing(id: id)
        }
        // Adjacent insertion slots are both no-ops in the visible root order.
        // Don't move past hidden children or detached sessions in that case.
        if destination != source && destination != source + 1 {
            store.moveSidebarSessions(from: offsets, to: destination)
        }
    }

    private func accessibilityMove(_ id: UUID, down: Bool, in order: [UUID]) {
        guard store.sidebarSessions.map(\.id) == order, let source = order.firstIndex(of: id),
              order.indices.contains(source + (down ? 1 : -1)) else { return }
        acceptMove(id, IndexSet(integer: source), down ? source + 2 : source - 1)
    }

    private var rowAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.25) }
    private var groups: [SidebarSessionGroup] { SidebarSessionGroup.snapshot(store) }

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
        let shortcutIDs = rootIDs.prefix(9)
        // The library paints grey selection; native table selection stays empty.
        List {
            ForEach(sessions) { group in
                let session = group.session
                let shortcut = shortcutIDs.firstIndex(of: session.id).map { $0 + 1 }
                VStack(alignment: .leading, spacing: 0) {
                    SessionRow(session: session, store: store,
                               rename: { beginRenaming(session) }, delete: { delete(session) })
                        .onTapGesture { activate(session.id) }
                        .accessibilityAction { activate(session.id) }
                        .accessibilityAddTraits(store.sidebarSelectionID == session.id ? [.isSelected] : [])
                        .accessibilityActions {
                            if store.canReorderSessions && session.id != rootIDs.first {
                                Button("Move Up") { accessibilityMove(session.id, down: false, in: rootIDs) }
                            }
                            if store.canReorderSessions && session.id != rootIDs.last {
                                Button("Move Down") { accessibilityMove(session.id, down: true, in: rootIDs) }
                            }
                        }
                    SidebarChildRows(children: group.children, animation: rowAnimation) { child in
                        SessionChildRowContent(child: child, store: store)
                            // Include the native row gutters in the background, then
                            // cancel that padding so the connector/text do not move.
                            .padding(.horizontal, SidebarRowHighlight.gutter)
                            .contentShape(Rectangle())
                            .background {
                                SidebarRowHighlight().opacity(store.sidebarSelectionID == child.id ? 1 : 0)
                            }
                            .padding(.horizontal, -SidebarRowHighlight.gutter)
                            .onTapGesture { activate(child.id) }
                            .accessibilityAction { activate(child.id) }
                            .accessibilityAction(named: "Delete Sub-agent") {
                                if store.canDeleteSession(child.id) { delete(child) }
                            }
                            .accessibilityAddTraits(store.sidebarSelectionID == child.id ? [.isSelected] : [])
                            .overlay {
                                SessionContextMenu(items: [
                                    .action("Delete Sub-agent", enabled: store.canDeleteSession(child.id)) { delete(child) }
                                ])
                            }
                    }
                    SessionRowMetadata(session: session, shortcut: shortcut)
                        .contentShape(Rectangle())
                        .onTapGesture { activate(session.id) }
                        .accessibilityAction { activate(session.id) }
                        .overlay {
                            ParentSessionContextMenu(session: session, store: store,
                                rename: { beginRenaming(session) }, delete: { delete(session) })
                        }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(SidebarFamilyDragSource(group: group, shortcut: shortcut, store: store) {
                    sessionDrag.provider(for: session.id, in: rootIDs)
                })
                .modifier(SidebarAnimatedHeight(animation: rowAnimation))
                // Inset the rows, not the scroll view, so its edge effect spans the sidebar.
                .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
                .listRowBackground(
                    SidebarRowHighlight()
                        .opacity(store.sidebarSelectionID == session.id || landing?.id == session.id ? 1 : 0)
                        .animation(landing == nil && !reduceMotion ? .easeOut(duration: 0.18) : nil, value: landing)
                        .padding(.horizontal, SidebarLayoutMetrics.edgeInset)
                )
            }
            .onInsert(of: store.canReorderSessions ? [SidebarSessionDrag.contentType] : []) { destination, providers in
                sessionDrag.receive(providers, at: destination, currentOrder: { store.sidebarSessions.map(\.id) },
                                    move: acceptMove)
            }
        }
        .listStyle(.sidebar)
        // Use the same List transaction for a drop and an external catalog change.
        // A matching persistence echo does not change the IDs or animate again.
        .animation(rowAnimation, value: rootIDs)
        .task(id: landing) {
            guard let pulse = landing else { return }
            // Commit one highlighted frame before fading. A later drop or a
            // disappearing sidebar cancels this delay instead of clearing a new pulse.
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            if landing == pulse { landing = nil }
        }
        .focusable(false)
        .background(WindowReference { renamePrompt.window = $0 })
    }
}

/// The lift is a rendering of the family, not a second interactive sidebar row.
private struct SidebarFamilyDragSource: ViewModifier {
    let group: SidebarSessionGroup
    let shortcut: Int?
    let store: ChatLibrary
    let provider: () -> NSItemProvider
    @Environment(\.colorScheme) private var colorScheme
    @State private var contentWidth: CGFloat?

    func body(content: Content) -> some View {
        // Keep the content's identity across navigation and drop persistence. Swapping
        // branches here would remount the family (including its animated child rows).
        content.onDrag { store.canReorderSessions ? provider() : NSItemProvider() } preview: {
            VStack(alignment: .leading, spacing: 0) {
                SessionRowTitle(session: group.session, store: store)
                ForEach(group.children) {
                    SessionChildRowContent(child: $0, store: store)
                }
                SessionRowMetadata(session: group.session, shortcut: shortcut)
            }
            // Match live wrapping before extending the tint into the row gutters.
            .frame(width: contentWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, SidebarRowHighlight.gutter)
            .background(SidebarRowHighlight())
            .environment(\.colorScheme, colorScheme)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
    }
}

struct SidebarNewSessionButton: View {
    let action: () -> Void

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                button.buttonStyle(.glass)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .tint(nil)
        .accentColor(nil)
        .help("New Session")
    }

    private var button: some View {
        Button(action: action) {
            Label("New Session", systemImage: "plus")
                .labelStyle(.iconOnly)
                .foregroundStyle(.primary)
                .font(.system(size: 14.5))
                // With the glass style’s padding, match the 36 pt sidebar toggle.
                .frame(width: 24, height: 24)
        }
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
    let session: SessionSummary
    let shortcut: Int?

    var body: some View {
        HStack {
            if let shortcut {
                Text("⌘\(shortcut)").monospacedDigit().fixedSize()
                    .help("Switch to session (⌘\(shortcut))")
                    .accessibilityLabel("Keyboard shortcut: Command \(shortcut)")
            }
            if let workspace = session.workspace {
                Text(URL(fileURLWithPath: workspace).lastPathComponent).lineLimit(1).help(workspace)
            }
            Spacer(minLength: 4)
            if !session.unreadable {
                Text(session.updatedAt, format: .dateTime.month(.abbreviated).day()).fixedSize()
                    .help(session.updatedAt.formatted(date: .long, time: .shortened))
            }
        }
        .font(.caption2).foregroundStyle(.secondary)
        .padding(.top, 3).padding(.bottom, 5)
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
            .action("Rename…", enabled: store.canRenameSession(session.id), perform: rename),
            .separator,
            .action("Delete Session", enabled: store.canDeleteSession(session.id), perform: delete)
        ])
    }
}

struct SessionRow: View {
    let session: SessionSummary
    let store: ChatLibrary
    let rename: () -> Void
    let delete: () -> Void

    var body: some View {
        SessionRowTitle(session: session, store: store)
            .contentShape(Rectangle())
            .overlay {
                ParentSessionContextMenu(session: session, store: store, rename: rename, delete: delete)
            }
            .accessibilityAction(named: "Rename Conversation") { if store.canRenameSession(session.id) { rename() } }
            .accessibilityAction(named: "Delete Session") { if store.canDeleteSession(session.id) { delete() } }
    }
}

private struct SessionRowTitle: View {
    let session: SessionSummary
    let store: ChatLibrary
    private var needsApproval: Bool { store.needsApproval(session.id) }
    private var needsAttention: Bool { store.needsAttention(session.id) }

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

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: session.title).font(.body.weight(.regular)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            // Reserve horizontal space only. Indicators may overflow vertically,
            // but must never increase a single-line title's layout height.
            Color.clear.frame(width: 16, height: 0)
                .overlay { status }
        }
        .padding(.top, 5)
        .padding(.bottom, 4)
    }
}
