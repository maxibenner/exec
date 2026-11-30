import Foundation
import Observation

/// Snapshot metadata authorizes presentation. The byte cache may also contain an
/// upload that hasn't been submitted yet; a Markdown UUID cannot expose it.
@MainActor @Observable final class ConversationImages {
    private(set) var references: [UUID: AgentImage] = [:]
    let direct = DirectMarkdownImages()
    var cache: [UUID: ImageAttachment] = [:]

    func updateReferences(_ values: [AgentImage]) {
        let next = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if references != next { references = next }
    }

    func attachment(_ id: UUID) -> ImageAttachment? {
        guard references[id] != nil else { return nil }
        return cache[id]
    }
}

extension AgentImage {
    var aspectRatio: CGFloat? {
        guard width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }
}
