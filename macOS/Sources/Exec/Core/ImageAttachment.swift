import Foundation
#if canImport(ExecRemote)
import ExecRemote
#endif

struct ImageAttachment: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    let name: String
    let mediaType: String
    let data: Data

    init(id: UUID = UUID(), name: String, mediaType: String, data: Data) {
        self.id = id; self.name = name; self.mediaType = mediaType; self.data = data
    }

    static let maximumCount = MessageImageLimits.count
    static let maximumTotalBytes = MessageImageLimits.bytes

    static func maximumSide(count: Int) -> Int { MessageImageLimits.maxSide(for: count) }

    static func validate(_ images: [Self]) throws {
        guard images.count <= maximumCount,
              images.allSatisfy({ !$0.data.isEmpty && ["image/jpeg", "image/png"].contains($0.mediaType) }),
              images.reduce(0, { $0 + $1.data.count }) <= maximumTotalBytes else {
            throw ExecError("Attach up to 600 images, totaling no more than 32 MiB after resizing.")
        }
    }
}
