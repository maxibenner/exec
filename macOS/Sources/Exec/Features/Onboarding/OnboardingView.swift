import SwiftUI

struct OnboardingView: View {
    let store: ChatLibrary
    /// Optional first-page mascot; uses the same decorative space as the page symbol.
    var welcomeArtwork: Image? = nil
    let dismiss: () -> Void
    @State private var page: Page = .provider

    private enum Page: Int, CaseIterable {
        case provider, tools, shortcuts

        var title: String {
            switch self {
            case .provider: "Connect a Provider"
            case .tools: "Choose your default tools"
            case .shortcuts: "Keyboard shortcuts"
            }
        }

        var symbol: String {
            switch self {
            case .provider: "puzzlepiece.extension"
            case .tools: "slider.horizontal.3"
            case .shortcuts: "keyboard"
            }
        }

        var subtitle: String {
            switch self {
            case .provider: "Connect an account or provide an API key."
            case .tools: "New sessions will start with this selection."
            case .shortcuts: "Exec works better with shortcuts. These are the most important ones."
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { area in
                ScrollView {
                    VStack(spacing: 24) {
                        VStack(spacing: 7) {
                            ZStack {
                                if page == .provider, let welcomeArtwork {
                                    welcomeArtwork.resizable().scaledToFit()
                                } else {
                                    RoundedRectangle(cornerRadius: 14).fill(Color.accentColor.opacity(0.09))
                                    Image(systemName: page.symbol)
                                        .font(.system(size: 28, weight: .medium))
                                        .symbolRenderingMode(.hierarchical)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .frame(width: 56, height: 56)
                            .accessibilityHidden(true)
                            .padding(.bottom, 6)
                            Text(page.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                                .accessibilityValue("Step \(page.rawValue + 1) of \(Page.allCases.count)")
                            Text(page.subtitle).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)

                        switch page {
                        case .provider: OnboardingProviderPage(store: store)
                        case .tools: OnboardingToolsPage(store: store)
                        case .shortcuts: OnboardingShortcutsPage()
                        }
                    }
                    .padding(.horizontal, 28).padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: area.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(page)
            }

            Divider()
            HStack {
                Spacer()
                Button("Previous") {
                    if let previous = Page(rawValue: page.rawValue - 1) { page = previous }
                }
                .disabled(page == .provider)
                Button(page == .shortcuts ? "Done" : "Next") {
                    if let next = Page(rawValue: page.rawValue + 1) { page = next } else { dismiss() }
                }
                .disabled(page == .provider && !store.hasConnectedProvider)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 540, height: 480)
        .onExitCommand { dismiss() }
    }
}

/// Check once per app launch, after restoration has loaded provider connections.
struct WelcomeOnLaunch {
    private var checked = false

    @MainActor mutating func shouldPresent(for store: ChatLibrary?) -> Bool {
        guard !checked, let store else { return false }
        checked = true
        return !store.hasConnectedProvider
    }
}
