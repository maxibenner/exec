#if canImport(UIKit)
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Inline transcript preview. The key must identify immutable bytes within the host/session.
@MainActor public final class TranscriptImageTile: UIView, UIContextMenuInteractionDelegate {
    public enum SaveDestination: String, CaseIterable {
        case files = "Save Image to Files"
        case photos = "Save Image to Photos"

        fileprivate var symbol: String { self == .files ? "square.and.arrow.down" : "photo" }
    }
    private typealias Payload = (Data, String)
    private enum State { case unavailable, preparing, ready, loading, failed, displayed }
    private var state = State.unavailable { didSet { render() } }
    private var key: String?
    public private(set) var generation = UUID()
    private var task: Task<Void, Never>?
    private var load: (@MainActor () async throws -> Payload)?
    private var save: (@MainActor (SaveDestination, Data, String) -> Void)?
    private var open: (@MainActor (Data, String) -> Void)?
    private var original: Payload?
    private var providedRatio: CGFloat?
    private var metadataRatio: CGFloat?
    private var decodedRatio: CGFloat?
    var layoutHint: CGFloat?
    var invalidateImageLayout: (() -> Void)?
    public var aspectRatio: CGFloat {
        decodedRatio ?? providedRatio ?? Self.valid(layoutHint) ?? metadataRatio ?? MarkdownImageLayout.fallbackAspectRatio
    }
    public var onAspectRatioChange: (() -> Void)?

    private let preview = UIImageView()
    private let download = UIButton(type: .system)
    private let downloadArrow = UIHostingConfiguration {
        SendArrowGlyph()
            .rotationEffect(.degrees(180))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }.margins(.all, 0).minSize(width: 0, height: 0).makeContentView()
    private let spinner = UIActivityIndicatorView(style: .medium)

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 8; layer.cornerCurve = .continuous; clipsToBounds = true
        preview.contentMode = .scaleAspectFit
        preview.isAccessibilityElement = false
        preview.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(openOriginal)))
        var configuration: UIButton.Configuration
        if #available(iOS 26.0, *) { configuration = .glass() }
        else { configuration = .gray() }
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .label
        download.configuration = configuration
        downloadArrow.backgroundColor = .clear
        downloadArrow.isUserInteractionEnabled = false
        downloadArrow.accessibilityElementsHidden = true
        downloadArrow.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        downloadArrow.frame = download.bounds
        download.addSubview(downloadArrow)
        download.isAccessibilityElement = false // The entire tile is one VoiceOver target.
        download.addTarget(self, action: #selector(startLoading), for: .primaryActionTriggered)
        addSubview(preview); addSubview(download); addSubview(spinner)
        addInteraction(UIContextMenuInteraction(delegate: self))
        isAccessibilityElement = true
        accessibilityIdentifier = "transcript-image-tile"
        render()
    }
    required init?(coder: NSCoder) { fatalError("Use init(frame:)") }
    deinit { task?.cancel() }

    /// Use a composer's thumbnail immediately while preparing the usual bounded raster.
    /// `cached` must only read local bytes. On a miss, `metadata` may request dimensions only.
    /// `load` runs only on activation; `save` receives the original bytes and MIME type, not the thumbnail.
    public func configure(key: String, label: String, aspectRatio: CGFloat?,
                          local: (data: Data, mime: String, preview: Data?)? = nil,
                          cached: @escaping @MainActor () async -> (Data, String)?,
                          load: @escaping @MainActor () async throws -> (Data, String),
                          save: @escaping @MainActor (SaveDestination, Data, String) -> Void,
                          open: (@MainActor (Data, String) -> Void)? = nil,
                          metadata: @escaping @MainActor () async -> CGFloat?) {
        let oldRatio = self.aspectRatio
        defer { notifyRatioChange(from: oldRatio) }
        let alt = label.trimmingCharacters(in: .whitespacesAndNewlines)
        accessibilityLabel = alt.isEmpty ? "Image" : alt
        self.load = load; self.save = save; self.open = open; providedRatio = Self.valid(aspectRatio)
        guard self.key != key else { return } // A streaming update isn't a new mount.
        task?.cancel(); generation = UUID(); self.key = key
        original = nil; decodedRatio = nil; metadataRatio = nil; preview.image = nil
        if let local, let thumbnail = local.preview.flatMap({ UIImage(data: $0) }) {
            preview.image = thumbnail; original = (local.data, local.mime); state = .displayed
        } else {
            state = local == nil ? .ready : .preparing
        }
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let payload: Payload? = if let local { (local.data, local.mime) } else { await cached() }
            if let payload, !Task.isCancelled,
               let thumb = await TranscriptThumbnailDecoder.shared.decode(payload), !Task.isCancelled {
                self?.display(thumb, payload: payload)
                return
            }
            guard !Task.isCancelled else { return }
            if local != nil { self?.original = nil; self?.preview.image = nil; self?.state = .ready }
            guard self?.providedRatio == nil, Self.valid(self?.layoutHint) == nil,
                  let ratio = Self.valid(await metadata()), !Task.isCancelled, let self else { return }
            let oldRatio = self.aspectRatio
            self.metadataRatio = ratio
            self.notifyRatioChange(from: oldRatio)
        }
    }

    public func reset() {
        task?.cancel(); task = nil; generation = UUID(); key = nil
        original = nil; preview.image = nil; load = nil; save = nil; open = nil
        providedRatio = nil; decodedRatio = nil; metadataRatio = nil; layoutHint = nil
        invalidateImageLayout = nil; onAspectRatioChange = nil
        accessibilityLabel = nil; state = .unavailable
    }

    @objc private func startLoading() {
        guard state == .ready || state == .failed, let load else { return }
        task?.cancel(); state = .loading
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let payload = try await load()
                guard !Task.isCancelled else { return }
                if let thumb = await TranscriptThumbnailDecoder.shared.decode(payload), !Task.isCancelled {
                    self?.display(thumb, payload: payload)
                } else if !Task.isCancelled { self?.state = .failed }
            } catch { if !Task.isCancelled { self?.state = .failed } }
        }
    }

    private func display(_ thumb: TranscriptThumbnailDecoder.Thumbnail, payload: Payload) {
        let oldRatio = aspectRatio
        original = payload; decodedRatio = thumb.ratio
        preview.image = UIImage(cgImage: thumb.image); state = .displayed
        notifyRatioChange(from: oldRatio)
    }
    private func notifyRatioChange(from oldRatio: CGFloat) {
        guard aspectRatio != oldRatio else { return }
        invalidateImageLayout?()
        onAspectRatioChange?()
    }
    private static func valid(_ ratio: CGFloat?) -> CGFloat? {
        guard let ratio, ratio.isFinite, ratio > 0 else { return nil }
        return ratio
    }

    private func render() {
        download.isHidden = state != .ready && state != .failed
        downloadArrow.isHidden = state != .ready
        if state == .loading { spinner.startAnimating() } else { spinner.stopAnimating() }
        accessibilityTraits = download.isHidden ? .image : [.button, .image]
        preview.isUserInteractionEnabled = state == .displayed && open != nil
        accessibilityHint = nil
        accessibilityCustomActions = nil
        switch state {
        case .unavailable: accessibilityValue = "Preview unavailable"
        case .preparing: accessibilityValue = nil
        case .ready:
            download.configuration?.image = nil // The shared, rotated send glyph supplies the label.
            accessibilityValue = "Download image"
        case .failed:
            download.configuration?.preferredSymbolConfigurationForImage = .init(pointSize: 15, weight: .medium)
            download.configuration?.image = UIImage(systemName: "arrow.clockwise")
            accessibilityValue = "Download failed. Retry download"
        case .loading: accessibilityValue = "Loading image"
        case .displayed:
            accessibilityValue = nil
            if open != nil {
                accessibilityTraits.insert(.button)
                accessibilityHint = "Opens the full-size image"
            }
            accessibilityCustomActions = SaveDestination.allCases.map { destination in
                UIAccessibilityCustomAction(name: destination.rawValue) { [weak self, generation] _ in
                    self?.saveOriginal(to: destination, generation: generation) ?? false
                }
            }
        }
    }
    public override func accessibilityActivate() -> Bool {
        if state == .displayed, open != nil { openOriginal(); return true }
        guard state == .ready || state == .failed else { return false }
        startLoading(); return true
    }
    public override func layoutSubviews() {
        super.layoutSubviews()
        preview.frame = bounds
        let side = min(44, bounds.width, bounds.height)
        download.bounds.size = CGSize(width: side, height: side)
        download.center = CGPoint(x: bounds.midX, y: bounds.midY); spinner.center = download.center
    }

    @objc private func openOriginal() {
        guard state == .displayed, let original else { return }
        open?(original.0, original.1)
    }

    /// Re-evaluate the thumbnail on dismissal; this cell may have moved or been reused.
    public func transitionSource() -> @MainActor () -> (UIView, CGRect)? {
        { [weak self, generation] in
            guard let self, self.generation == generation, state == .displayed, let image = preview.image,
                  !preview.bounds.isEmpty else { return nil }
            let scale = min(preview.bounds.width / image.size.width, preview.bounds.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            return (preview, CGRect(x: preview.bounds.midX - size.width / 2, y: preview.bounds.midY - size.height / 2,
                                    width: size.width, height: size.height))
        }
    }

    @discardableResult private func saveOriginal(to destination: SaveDestination, generation: UUID) -> Bool {
        guard self.generation == generation, let original, let save else { return false }
        save(destination, original.0, original.1); return true
    }
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard state == .displayed else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self, generation] _ in
            UIMenu(children: SaveDestination.allCases.map { destination in
                UIAction(title: destination.rawValue, image: UIImage(systemName: destination.symbol)) { _ in
                    self?.saveOriginal(to: destination, generation: generation)
                }
            })
        }
    }
}

/// Serialize ImageIO work off the UI actor; also bound the input and raster size of each job.
private actor TranscriptThumbnailDecoder {
    static let shared = TranscriptThumbnailDecoder()
    struct Thumbnail { let image: CGImage; let ratio: CGFloat }
    func decode(_ payload: (Data, String)) -> Thumbnail? {
        let (data, mime) = payload
        guard !Task.isCancelled, !data.isEmpty, data.count <= 8 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              (mime == "image/png" && type == UTType.png.identifier) || (mime == "image/jpeg" && type == UTType.jpeg.identifier),
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w * h <= 32_000_000,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024, kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let rotated = (5...8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1)
        return Thumbnail(image: image, ratio: rotated ? CGFloat(h) / CGFloat(w) : CGFloat(w) / CGFloat(h))
    }
}
#endif
