import SwiftUI

struct PairingQRCodePopup: View {
    let code: PairingQRCode
    var pasteboard: NSPasteboard = .general
    let dismiss: () -> Void
    @FocusState private var cancelFocused: Bool

    var body: some View {
        VStack(spacing: MediaPopupAppearance.actionGap) {
            Image(nsImage: code.image)
                .interpolation(.none)
                .resizable()
                .frame(width: 220, height: 220)
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(.white, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("Pairing QR code")
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .focused($cancelFocused)
                Button("Copy to clipboard", action: copyToClipboard)
                    .buttonStyle(.borderedProminent)
            }
        }
        .buttonStyle(.bordered)
        .tint(nil)
        .accentColor(nil)
        .padding(24)
        .frame(width: 292) // 220-point code, 12-point white border, 24-point card insets.
        .background { MediaPopupAppearance.background }
        .onAppear { cancelFocused = true }
    }

    func copyToClipboard() {
        pasteboard.clearContents()
        if pasteboard.setString(code.text, forType: .string) {
            dismiss()
        }
    }
}
