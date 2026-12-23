import AppKit
import ExecTranscript
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Ephemeral previews, scoped to one conversation. The app only talks to its
/// bundled helper; it never opens a Markdown path or connects to an image host.
@MainActor @Observable final class DirectMarkdownImages {
    enum State {
        case available, loading(since: TimeInterval), loaded(NSImage, Data), unavailable
    }

    private typealias Preview = (raster: CGImage, original: Data)

    // Shared by the decoded thumbnails and their original compressed bytes.
    private static let cacheByteLimit = 480 * 1024 * 1024
    private var conversationID: UUID?
    private var states: [MarkdownImageSource: State] = [:]
    @ObservationIgnored private var transport: (any AgentTransport)?
    @ObservationIgnored private var queue: [(MarkdownImageSource, String)] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var cachedBytes = 0
    @ObservationIgnored private var cached: [(source: MarkdownImageSource, bytes: Int)] = []

    func connect(_ id: UUID, transport: any AgentTransport) {
        guard conversationID != id else { return }
        clear()
        self.transport = transport
        conversationID = id
    }

    func disconnect() {
        conversationID = nil
        transport = nil
        clear()
    }

    func clear() {
        stopWorker()
        states.removeAll()
        cached.removeAll()
        cachedBytes = 0
    }

    func cancelPending() {
        guard worker != nil else { return }
        stopWorker()
        states = states.filter { if case .loading = $0.value { false } else { true } }
    }

    private func stopWorker() {
        worker?.cancel()
        worker = nil
        queue.removeAll()
    }

    func state(for source: MarkdownImageSource) -> State {
        if let state = states[source] { return state }
        return conversationID != nil ? .available : .unavailable
    }

    /// Enqueue a direct image when visible in the transcript or selected in its gallery.
    func display(_ source: MarkdownImageSource) {
        let value: String
        switch source {
        case .asset: return
        case let .workspace(path):
            // A workspace draw must never reach the helper’s URL-fetch branch.
            guard !path.contains("://") else { return }
            value = path
        case let .https(url):
            guard url.prefix(8).lowercased() == "https://" else { return }
            value = url
        }
        guard case .available = state(for: source), let conversationID, let transport else { return }
        states[source] = .loading(since: ProcessInfo.processInfo.systemUptime)
        queue.append((source, value))
        guard worker == nil else { return }
        // One bounded response and decode at a time. Remember failures (and
        // successes) across redraw and row recycling rather than retrying them.
        let endpoint = AgentAPI.path(conversationID, "/markdown-image")
        worker = Task { [weak self] in
            while !Task.isCancelled, let job = self?.dequeue() {
                let preview = try? await Self.fetch(job.1, endpoint: endpoint, transport: transport)
                guard !Task.isCancelled else { return }
                self?.finish(job.0, preview: preview)
            }
        }
    }

    private func dequeue() -> (MarkdownImageSource, String)? {
        if !queue.isEmpty { return queue.removeFirst() }
        worker = nil
        return nil
    }

    private func finish(_ source: MarkdownImageSource, preview: Preview?) {
        guard let preview else { states[source] = .unavailable; return }
        let bytes = preview.raster.bytesPerRow * preview.raster.height + preview.original.count
        // The budget bounds retained data, not the number of images a conversation
        // can display. An evicted image can load again when drawn.
        while cachedBytes + bytes > Self.cacheByteLimit, !cached.isEmpty {
            let oldest = cached.removeFirst()
            states[oldest.source] = nil
            cachedBytes -= oldest.bytes
        }
        cached.append((source, bytes))
        cachedBytes += bytes
        states[source] = .loaded(NSImage(cgImage: preview.raster, size: .zero), preview.original)
    }

    private nonisolated static func fetch(_ source: String, endpoint: String, transport: any AgentTransport) async throws -> Preview {
        struct Request: Encodable { let source: String }
        struct Response: Decodable { let base64: String }
        try Task.checkCancellation()
        let data = try await transport.request("POST", endpoint, body: JSONEncoder().encode(Request(source: source)))
        try Task.checkCancellation()
        let byteLimit = 8 * 1024 * 1024
        let base64Limit = (byteLimit + 2) / 3 * 4
        guard data.count <= base64Limit + 1024,
              let response = try? JSONDecoder().decode(Response.self, from: data), response.base64.utf8.count <= base64Limit,
              let bytes = Data(base64Encoded: response.base64), !bytes.isEmpty, bytes.count <= byteLimit,
              let image = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(image) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier].contains(type), CGImageSourceGetCount(image) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 32_000_000,
              let preview = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1024
              ] as CFDictionary) else { throw ExecError("Invalid Markdown image.") }
        return (raster: preview, original: bytes)
    }

    deinit { worker?.cancel() }
}
