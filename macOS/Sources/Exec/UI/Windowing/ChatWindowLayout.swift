import SwiftUI

enum SidebarLayoutMetrics {
    static let minimumSessionWidth: CGFloat = 440
    // Leave room for the default sidebar and native divider at minimum window size.
    static let minimumDetailWidth: CGFloat = 196
    // Match the native toolbar's sidebar toggle gutter.
    static let edgeInset: CGFloat = 8
    // Align nested titles with the folder name after its icon and spacing.
    static let folderIndent: CGFloat = 16 + edgeInset
    static let rowGap: CGFloat = 1
}

/// Keep the split view and sizing constraints mounted while local data
/// becomes available. Startup changes the contents, not the window's structure.
struct ChatWindowLayout<Sidebar: View, Detail: View>: View {
    @State private var columnVisibility: NavigationSplitViewVisibility
    private let sidebarRevealRequest: Int
    private let onSidebarVisibilityChange: (Bool) -> Void
    private let sidebar: Sidebar
    private let detail: Detail

    init(initiallyShowsSidebar: Bool, sidebarRevealRequest: Int = 0,
         onSidebarVisibilityChange: @escaping (Bool) -> Void = { _ in },
         @ViewBuilder sidebar: () -> Sidebar, @ViewBuilder detail: () -> Detail) {
        _columnVisibility = State(initialValue: initiallyShowsSidebar ? .all : .detailOnly)
        self.sidebarRevealRequest = sidebarRevealRequest
        self.onSidebarVisibilityChange = onSidebarVisibilityChange
        self.sidebar = sidebar()
        self.detail = detail()
    }

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                // Lay out the native split view against the full window bounds so
                // its sidebar material reaches the bottom, without an inset correction.
                GeometryReader { geometry in
                    splitView.frame(width: geometry.size.width, height: geometry.size.height)
                }
                .ignoresSafeArea(.container)
            } else {
                splitView
            }
        }
        .background(WindowReference { ChatWindowAppearance.configure($0) })
        .frame(minWidth: SidebarLayoutMetrics.minimumSessionWidth, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
    }

    private var splitView: some View {
        // Share visibility with the native toggle. Mutating only AppKit's collapse
        // state lets SwiftUI restore its stale value on unrelated content updates.
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } detail: {
            detail
                .frame(minWidth: SidebarLayoutMetrics.minimumDetailWidth, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
                .background(.background)
                .background(SidebarResizeBehavior { visible in
                    let actual: NavigationSplitViewVisibility = visible ? .all : .detailOnly
                    if columnVisibility != actual { columnVisibility = actual }
                })
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: columnVisibility) { _, visibility in
            // Persist native toolbar/menu toggles as well as creation reveals.
            onSidebarVisibilityChange(visibility != .detailOnly)
        }
        .onChange(of: sidebarRevealRequest) { _, _ in
            guard columnVisibility != .all else { return }
            withAnimation { columnVisibility = .all }
        }
    }
}
