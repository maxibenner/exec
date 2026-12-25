import ExecTranscript
import SwiftUI

struct OnboardingView: View {
    let store: ChatLibrary
    /// Optional first-page mascot; uses the same decorative space as the page symbol.
    var welcomeArtwork: Image? = nil
    let finish: () -> Void
    @State private var page: Page = .provider

    private enum Page: Int, CaseIterable {
        case provider, tools, shortcuts, hint

        var title: String {
            switch self {
            case .provider: "Connect a Provider"
            case .tools: "Choose default permissions"
            case .shortcuts: "Keyboard shortcuts"
            case .hint: "Hints"
            }
        }

        var symbol: String {
            switch self {
            case .provider: "puzzlepiece.extension"
            case .tools: "slider.horizontal.3"
            case .shortcuts: "keyboard"
            case .hint: "magnifyingglass"
            }
        }

        var subtitle: String {
            switch self {
            case .provider: "Connect an account or provide an API key."
            case .tools: "New sessions will start with this selection."
            case .shortcuts: "Exec works better with shortcuts. These are the most important ones."
            case .hint: "Highlight text to follow up without polluting session context."
            }
        }
    }

    var body: some View {
        GeometryReader { area in
            ScrollView {
                VStack(spacing: 28) {
                    pageContent
                    navigation
                }
                .frame(maxWidth: 484)
                .padding(.horizontal, 28).padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(page)
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 720, minHeight: 480)
        .onChange(of: store.hasConnectedProvider) { _, connected in
            if !connected { page = .provider }
        }
    }

    private var navigation: some View {
        HStack(spacing: 18) {
            Text("Page \(page.rawValue + 1) of \(Page.allCases.count)")
                .monospacedDigit()
                .accessibilityIdentifier("welcome-progress")
                .foregroundStyle(.secondary)

            Button {
                if let previous = Page(rawValue: page.rawValue - 1) { page = previous }
            } label: {
                Text("Previous").frame(minWidth: 64)
            }
            .disabled(page == .provider)
            .accessibilityIdentifier("welcome-previous")

            Button {
                if let next = Page(rawValue: page.rawValue + 1) { page = next } else { finish() }
            } label: {
                Text(page == Page.allCases.last ? "Done" : "Next").frame(minWidth: 64)
            }
            .disabled(page == .provider && !store.hasConnectedProvider)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("welcome-next")
        }
    }

    private static let hintArtwork = Bundle.main.url(forResource: "InvestigateHint", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    private var pageContent: some View {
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
            case .hint:
                if let artwork = Self.hintArtwork {
                    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                    Image(nsImage: artwork)
                        .resizable().scaledToFit()
                        .clipShape(shape)
                        .overlay { shape.strokeBorder(ToolCardAppearance.outline).allowsHitTesting(false) }
                        .frame(maxWidth: 384)
                        .accessibilityLabel("Selected text with the Investigate magnifying glass above it.")
                }
            }
        }
    }
}

extension View {
    /// Allow Quit while the provider credential sheet is attached.
    func allowsQuitDuringOnboarding() -> some View {
        background(WindowReference { $0?.preventsApplicationTerminationWhenModal = false })
    }
}
