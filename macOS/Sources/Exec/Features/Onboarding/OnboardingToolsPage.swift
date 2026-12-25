import SwiftUI

struct OnboardingToolsPage: View {
    let store: ChatLibrary

    var body: some View {
        GroupBox {
            DefaultPermissionRows(store: store)
                .padding(12)
        }
        .frame(maxWidth: 384)
    }
}
