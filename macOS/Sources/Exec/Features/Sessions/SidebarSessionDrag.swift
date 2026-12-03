import Foundation
import UniformTypeIdentifiers

@MainActor final class SidebarSessionDrag {
    static let contentType = UTType(exportedAs: "local.exec.sidebar-session-drag", conformingTo: .data)

    private struct Source {
        let token: Data
        let id: UUID
        let order: [UUID]
    }

    private var source: Source?

    func provider(for id: UUID, in order: [UUID]) -> NSItemProvider {
        source = nil
        let provider = NSItemProvider()
        guard order.contains(id), Set(order).count == order.count else { return provider }

        // The framework can rewrap the provider. Only an opaque nonce crosses that boundary.
        let token = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        source = Source(token: token, id: id, order: order)
        provider.registerDataRepresentation(forTypeIdentifier: Self.contentType.identifier,
                                            visibility: .ownProcess) { @Sendable completion in
            completion(token, nil)
            return nil
        }
        return provider
    }

    func receive(_ providers: [NSItemProvider], at destination: Int,
                 currentOrder: @escaping @MainActor () -> [UUID],
                 move: @escaping @MainActor (_ id: UUID, _ offsets: IndexSet, _ destination: Int) -> Void) {
        let type = Self.contentType.identifier
        guard providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(type), let source,
              (0...source.order.count).contains(destination), currentOrder() == source.order else { return }

        provider.loadDataRepresentation(forTypeIdentifier: type) { @Sendable [weak self] data, error in
            guard error == nil, data == source.token else { return }
            Task { @MainActor in
                // A newer drag or another completion may have claimed this drop while loading.
                guard let self, self.source?.token == source.token else { return }
                self.source = nil
                let order = currentOrder()
                guard order == source.order, let index = order.firstIndex(of: source.id) else { return }
                // Forward valid no-ops too: the sidebar can fade the dragged row without selecting it.
                move(source.id, IndexSet(integer: index), destination)
            }
        }
    }
}
