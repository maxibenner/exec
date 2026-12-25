import AVKit
import Combine
import SwiftUI

struct ChatVideoPlayback {
    let player: AVPlayer
    let item: AVPlayerItem
    let size: CGSize

    // Only borrow a staged file or the verified input of its owning session.
    static func sourceURL(for video: FileAttachment, profile: URL?) throws -> URL {
        try FileAttachment.validate([video])
        guard FileAttachment.isVideo(video.name) else { throw CocoaError(.fileReadUnsupportedScheme) }
        let source: URL
        if let staged = video.staged {
            source = staged.url
        } else {
            guard let profile, let session = video.previewSessionID else { throw ExecError("Video attachment unavailable.") }
            let prefix = "$SESSION/inputs/"
            guard let path = video.path, path.hasPrefix(prefix) else { throw CocoaError(.fileReadNoPermission) }
            let name = String(path.dropFirst(prefix.count))
            guard !name.isEmpty, !name.contains("/"), name != "..", name != "." else { throw CocoaError(.fileReadNoPermission) }
            source = profile.appendingPathComponent("sessions").appendingPathComponent(session.uuidString.lowercased())
                .appendingPathComponent("inputs").appendingPathComponent(name)
            guard source.resolvingSymlinksInPath().path == source.path else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }
        return source
    }

    static func load(_ video: FileAttachment, profile: URL?) async throws -> Self {
        let url = try sourceURL(for: video, profile: profile)
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard try await asset.load(.isPlayable), let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ExecError("Video unavailable.")
        }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let size = CGRect(origin: .zero, size: natural).applying(transform).size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw ExecError("Video unavailable.")
        }
        try Task.checkCancellation()
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        return Self(player: player, item: item, size: size)
    }
}

struct ChatVideoViewport: NSViewRepresentable {
    let player: AVPlayer
    let onReady: () -> Void

    final class Coordinator {
        var readiness: AnyCancellable?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        view.showsSharingServiceButton = false
        view.allowsPictureInPicturePlayback = false
        view.allowsVideoFrameAnalysis = false
        view.wantsLayer = true
        view.layer?.cornerRadius = ChatImageAppearance.cornerRadius
        view.layer?.masksToBounds = true
        context.coordinator.readiness = view.publisher(for: \.isReadyForDisplay)
            .first(where: { $0 })
            .receive(on: DispatchQueue.main)
            .sink { _ in onReady() }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.readiness = nil
        view.player?.pause()
        view.player = nil
    }
}
