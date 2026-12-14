import SwiftUI

/// Welcome and the session split view share a window but never appear behind one another.
struct MainWindowContent<Chat: View>: View {
    let startup: ChatStartup
    @ViewBuilder let chat: () -> Chat

    var body: some View {
        if startup.showsWelcome, let store = startup.store {
            OnboardingView(store: store) {
                store.showOnboardingOnLaunch = false
                startup.showsWelcome = false
            }
            .toolbar(.hidden, for: .windowToolbar)
            .background(WindowReference { ChatWindowAppearance.configure($0, onboarding: true) })
        } else if startup.isReadyForPresentation {
            chat()
        } else {
            // macOS 14 can show the window before provider restoration has finished.
            Color.clear.frame(minWidth: 720, minHeight: 480)
        }
    }
}
