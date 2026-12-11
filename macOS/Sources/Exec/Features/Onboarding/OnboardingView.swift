import SwiftUI

struct OnboardingView: View {
    let store: ChatLibrary
    @Binding var showOnStartup: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var page: Page = .provider

    private enum Page: Int, CaseIterable {
        case provider, tools, shortcuts

        var title: String {
            switch self {
            case .provider: "Connect a provider"
            case .tools: "Choose your default tools"
            case .shortcuts: "Keyboard shortcuts"
            }
        }

        var subtitle: String {
            switch self {
            case .provider: "Use a provider account to chat. You can also connect later in Settings."
            case .tools: "Choose which tools are available in new sessions. Existing sessions won’t change."
            case .shortcuts: "Navigate sessions and control the conversation from your keyboard."
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Welcome to Exec").font(.headline)
                    Spacer()
                    Text("Step \(page.rawValue + 1) of \(Page.allCases.count)")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 5) {
                    ForEach(Page.allCases, id: \.self) { segment in
                        Capsule().fill(segment.rawValue <= page.rawValue ? Color.accentColor : Color.secondary.opacity(0.18))
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
                Text(page.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                    .padding(.top, 10)
                Text(page.subtitle).foregroundStyle(.secondary)
            }
            .padding([.top, .horizontal], 24)

            Group {
                switch page {
                case .provider: OnboardingProviderPage(store: store)
                case .tools: ToolsSettingsView(store: store).scrollContentBackground(.hidden)
                case .shortcuts: OnboardingShortcutsPage()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()
            HStack {
                Toggle("Show on startup", isOn: $showOnStartup).toggleStyle(.checkbox)
                Spacer()
                Button("Previous") {
                    if let previous = Page(rawValue: page.rawValue - 1) { page = previous }
                }
                .disabled(page == .provider)
                Button(page == .shortcuts ? "Done" : "Next") {
                    if let next = Page(rawValue: page.rawValue + 1) { page = next } else { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
        }
        .frame(width: 540, height: 480)
        .onExitCommand { dismiss() }
    }
}
