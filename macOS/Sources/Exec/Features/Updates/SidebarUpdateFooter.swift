import SwiftUI

struct SidebarUpdateFooter<NewSession: View, Banner: View>: ViewModifier {
    let showsUpdate: Bool
    @ViewBuilder var newSession: () -> NewSession
    @ViewBuilder var banner: () -> Banner
    @State private var bannerHeight: CGFloat = 0
    @State private var newSessionHeight: CGFloat = 0

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                // Reserve room to scroll the last row clear of the floating button.
                .contentMargins(.bottom, newSessionHeight, for: .scrollContent)
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    if showsUpdate {
                        paddedBanner
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { bannerHeight = $0 }
                    }
                }
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .scrollEdgeEffectHidden(!showsUpdate, for: .bottom)
                .overlay(alignment: .bottomTrailing) {
                    // The button follows the banner without becoming part of the scroll-edge effect.
                    newSession()
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { newSessionHeight = $0 }
                        .padding(.bottom, showsUpdate ? bannerHeight : 0)
                }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .trailing, spacing: 0) {
                    newSession()
                    if showsUpdate { paddedBanner }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private var paddedBanner: some View {
        Group {
            if #available(macOS 26.0, *) {
                banner().glassEffect(.regular, in: .rect(cornerRadius: 8))
            } else {
                banner()
            }
        }
        .padding([.horizontal, .bottom], 12)
        .padding(.top, 8)
        .frame(maxWidth: .infinity)
    }
}
