import Photos
import ExecRemote

/// The tile supplies the validated original, never its downsampled display image.
@MainActor struct TranscriptPhotoSaver {
    var authorization: @MainActor () async -> PHAuthorizationStatus = {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard status == .notDetermined else { return status }
        return await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    }
    var addPhoto: @MainActor (Data) async throws -> Void = { original in
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: original, options: nil)
        }
    }

    func save(_ original: Data, isCurrent: () -> Bool) async throws {
        guard isCurrent() else { return }
        let status = await authorization()
        // The permission sheet may have outlived this tile, conversation, or host.
        guard isCurrent() else { return }
        switch status {
        case .authorized, .limited:
            do { try await addPhoto(original) }
            catch { throw RemoteFailure("\(error.localizedDescription) Try again or choose Save Image to Files.") }
        case .denied:
            throw RemoteFailure("Allow Exec Remote to add photos in Settings, or choose Save Image to Files.")
        default:
            throw RemoteFailure("Adding images to Photos is unavailable. Choose Save Image to Files instead.")
        }
    }
}
