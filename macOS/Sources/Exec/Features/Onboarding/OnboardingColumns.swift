import SwiftUI

/// One native group box, divided into two equal reading columns.
struct OnboardingColumns<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            leading().padding(.horizontal, 12).frame(maxWidth: .infinity)
            Divider()
            trailing().padding(.horizontal, 12).frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
