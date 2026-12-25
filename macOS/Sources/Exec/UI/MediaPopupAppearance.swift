import SwiftUI

/// Shared card treatment for the pairing QR code and enlarged image previews.
enum MediaPopupAppearance {
    static let actionGap: CGFloat = 12
    static let entryOffset: CGFloat = -8
    static let fade = Animation.easeInOut(duration: 0.18)

    static func cardTransition(reduceMotion: Bool) -> AnyTransition {
        // Enter from just above the resting position; reverse the trip on dismissal.
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: entryOffset))
    }

    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 20) }

    @ViewBuilder static var background: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.regularMaterial)
        }
    }
}

extension View {
    /// A modal for this pane only. The presenter owns the backdrop and the fitting
    /// proposal; the card never needs to know about the window, toolbar or sidebar.
    func mediaPopup<Item: Identifiable, Card: View>(item: @escaping () -> Item?, dismiss: @escaping () -> Void,
        @ViewBuilder card: @escaping (Item, CGSize) -> Card) -> some View {
        modifier(MediaPopup(item: item, dismiss: dismiss, card: card))
    }
}

private struct MediaPopup<Item: Identifiable, Card: View>: ViewModifier {
    let item: () -> Item?
    let dismiss: () -> Void
    let card: (Item, CGSize) -> Card
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let item = item()
        content
            .disabled(item != nil)
            .allowsHitTesting(item == nil)
            .accessibilityHidden(item != nil)
            .overlay {
                GeometryReader { pane in
                    ZStack {
                        if let item {
                            Color.black.opacity(0.3)
                                .contentShape(Rectangle())
                                .onTapGesture(perform: dismiss)
                                .accessibilityHidden(true)
                                .transition(.opacity)
                            card(item, pane.size)
                                .background {
                                    // Blank space within the card isn't the backdrop.
                                    Color.clear.contentShape(MediaPopupAppearance.shape).onTapGesture { }
                                        .accessibilityHidden(true)
                                }
                                .onExitCommand(perform: dismiss)
                                .id(item.id)
                                .transition(MediaPopupAppearance.cardTransition(reduceMotion: reduceMotion))
                                .zIndex(1)
                        }
                    }
                    .frame(width: pane.size.width, height: pane.size.height)
                    .animation(MediaPopupAppearance.fade, value: item?.id)
                }
                .clipped()
                // The card and backdrop outlive the item during their exit transition.
                // Gate their stable container so the next click reaches the pane.
                .allowsHitTesting(item != nil)
            }
    }
}
