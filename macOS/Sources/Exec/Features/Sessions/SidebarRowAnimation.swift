import SwiftUI

@Observable final class SessionReflow {
    let root: CGFloat
    let nested: CGFloat
    var shortcut: Int?
    var nesting: CGFloat
    var height: CGFloat { root + ((nested - root) * nesting).rounded() }

    init(root: CGFloat, nested: CGFloat, nesting: CGFloat) {
        self.root = root
        self.nested = nested
        self.nesting = nesting
    }
}

extension EnvironmentValues {
    @Entry var sessionReflow: SessionReflow?
}

/// Keep ordinary renames clipped, but let the two endpoint layouts dissolve
/// at their natural height while the folder move controls the title frame.
struct SidebarTitleClip: ViewModifier {
    @Environment(\.sessionReflow) private var reflow

    func body(content: Content) -> some View {
        let overflow = reflow.map { $0.nested - $0.height } ?? 0
        content.clipShape(Rectangle().inset(by: -overflow))
    }
}

/// Animate the allocated family height, not only its drawing. A native List row
/// otherwise adopts the new fitting size before its children finish transitioning.
struct SidebarAnimatedHeight: ViewModifier {
    @Environment(\.sessionReflow) private var reflow
    let animation: Animation?
    @State private var measured: CGSize?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { updated in
                // Same-width corrections can arrive after child IDs reconcile.
                // Retarget them, but never animate initial sizing or a resize.
                withAnimation(measured?.width == updated.width ? animation : nil) {
                    measured = updated
                }
            }
            .modifier(InterpolatedHeight(height: reflow == nil ? measured?.height ?? 0 : 0))
    }

    struct InterpolatedHeight: AnimatableModifier {
        nonisolated var height: CGFloat
        nonisolated var animatableData: CGFloat {
            get { height }
            set { height = newValue }
        }

        func body(content: Content) -> some View {
            content.frame(height: height > 0 ? height : nil, alignment: .top)
        }
    }
}

/// List does not reliably run insertion transitions within an existing row.
/// Use a separate opacity transaction; removal uses the row's opacity transition.
struct SidebarChildAppearance: ViewModifier {
    let visible: Bool
    let animation: Animation?
    let reveal: () -> Void

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .onChange(of: visible, initial: true) { _, visible in
                // Rapid removal/reinsertion can retain the view without onAppear.
                guard !visible else { return }
                withAnimation(animation, reveal)
            }
    }
}
