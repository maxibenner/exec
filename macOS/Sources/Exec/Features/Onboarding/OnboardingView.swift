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
            case .tools: "Choose your default tools"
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
        VStack(alignment: .leading, spacing: 0) {
            if page == .hint {
                pageContent.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { area in
                    ScrollView {
                        pageContent.frame(maxWidth: .infinity, minHeight: area.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(page)
                }
            }

            Divider()
            HStack {
                Text("Page \(page.rawValue + 1) of \(Page.allCases.count)")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Previous") {
                    if let previous = Page(rawValue: page.rawValue - 1) { page = previous }
                }
                .disabled(page == .provider)
                Button(page == Page.allCases.last ? "Done" : "Next") {
                    if let next = Page(rawValue: page.rawValue + 1) { page = next } else { finish() }
                }
                .disabled(page == .provider && !store.hasConnectedProvider)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 540, height: 480)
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
                    let shape = RoundedRectangle(cornerRadius: ToolCardAppearance.cornerRadius)
                    Image(nsImage: artwork)
                        .resizable().scaledToFit()
                        .clipShape(shape)
                        .overlay { shape.strokeBorder(ToolCardAppearance.outline).allowsHitTesting(false) }
                        .padding(.horizontal, 16)
                        .accessibilityLabel("Selected text with the Investigate magnifying glass above it.")
                }
            }
        }
        .padding(.horizontal, 28).padding(.vertical, 24)
    }
}

extension View {
    /// Allow the standard app Quit action while this sheet is attached, without making it dismissible.
    func allowsQuitDuringOnboarding() -> some View {
        background(WindowReference { $0?.preventsApplicationTerminationWhenModal = false })
    }

    func onboardingSheet(store: ChatLibrary?, isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) {
            if let store {
                OnboardingView(store: store) { isPresented.wrappedValue = false }
                    .interactiveDismissDisabled()
                    .allowsQuitDuringOnboarding()
            }
        }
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
