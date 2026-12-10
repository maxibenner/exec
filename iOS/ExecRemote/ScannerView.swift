import SwiftUI
import VisionKit
import AVFoundation

enum PairingMethod { case qr, manual }

/// The presenting page owns both methods. Cancelling either one leaves that page in place.
struct PairingPresentation: ViewModifier {
    @Binding var method: PairingMethod?
    let canPair: Bool
    let pair: (String) -> Void
    @State private var draft = ""
    @State private var scanResult: String?

    private func presented(_ choice: PairingMethod) -> Binding<Bool> {
        Binding(get: { method == choice }, set: { if !$0 && method == choice { method = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert("Set Up Manually", isPresented: presented(.manual)) {
                TextField("Pairing invitation", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .privacySensitive()
                    .accessibilityIdentifier("manual-pairing-code")
                Button("Cancel", role: .cancel) { draft = "" }
                Button("Pair Device") {
                    let invitation = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    draft = ""
                    if canPair && !invitation.isEmpty { pair(invitation) }
                }
                .disabled(!canPair || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: { Text("Paste the pairing invitation from your host.") }
            .sheet(isPresented: presented(.qr), onDismiss: {
                guard let invitation = scanResult else { return }
                scanResult = nil
                if canPair { pair(invitation) }
            }) {
                ScannerView(cancel: { method = nil }, scanned: { invitation in
                    guard method == .qr else { return }
                    scanResult = invitation
                    method = nil
                })
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
            }
    }
}

private struct ScannerView: View {
    let cancel: () -> Void
    let scanned: (String) -> Void
    @State private var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Group {
                if DataScannerViewController.isSupported && authorization == .notDetermined {
                    ProgressView()
                } else if authorization == .authorized && DataScannerViewController.isSupported && DataScannerViewController.isAvailable && failure == nil {
                    CameraScanner(scanned: scanned, failed: { failure = $0 })
                        .clipShape(RoundedRectangle(cornerRadius: 24))
                        // Match the native Back button’s inset.
                        .padding([.horizontal, .bottom], 16)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView {
                        Label("Camera Unavailable", systemImage: "qrcode.viewfinder")
                    } description: {
                        Text(failure ?? "Go back and choose Set Up Manually to paste your invitation instead.")
                    }
                }
            }
            .navigationTitle("Pair via QR Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back", systemImage: "chevron.backward", action: cancel)
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.circle)
                }
            }
            .task {
                guard DataScannerViewController.isSupported, authorization == .notDetermined else { return }
                _ = await AVCaptureDevice.requestAccess(for: .video)
                authorization = AVCaptureDevice.authorizationStatus(for: .video)
            }
        }
    }
}
private struct CameraScanner: UIViewControllerRepresentable {
    let scanned: (String) -> Void
    let failed: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(scanned: scanned, failed: failed) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced, recognizesMultipleItems: false, isGuidanceEnabled: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        let coordinator = context.coordinator
        Task { @MainActor in
            guard !coordinator.finished else { return }
            do { try scanner.startScanning() } catch { coordinator.failed("Could not start the camera. Close the scanner and check camera access in Settings.") }
        }
        return scanner
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.finished = true
        controller.delegate = nil
        controller.stopScanning()
    }
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let scanned: (String) -> Void
        let failed: (String) -> Void
        var finished = false
        init(scanned: @escaping (String) -> Void, failed: @escaping (String) -> Void) { self.scanned = scanned; self.failed = failed }
        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            guard !finished else { return }
            finished = true
            failed("Camera scanning became unavailable. Close the scanner and check camera access in Settings.")
        }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !finished else { return }
            for item in addedItems {
                if case .barcode(let code) = item, let text = code.payloadStringValue {
                    finished = true; dataScanner.stopScanning(); scanned(text); return
                }
            }
        }
    }
}
