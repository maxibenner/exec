import Foundation
import UniformTypeIdentifiers

@MainActor struct SidebarSessionDragTests {
    private struct Move: Equatable {
        let id: UUID
        let offsets: IndexSet
        let destination: Int
    }

    @MainActor private final class Log {
        var moves: [Move] = []
        func record(_ id: UUID, _ offsets: IndexSet, _ destination: Int) {
            moves.append(Move(id: id, offsets: offsets, destination: destination))
        }
    }

    private func drop(_ providers: [NSItemProvider], on drag: SidebarSessionDrag, at destination: Int,
                      order: @escaping @MainActor () -> [UUID], afterReceive: () -> Void = {}) async throws -> [Move] {
        var log = Log()
        drag.receive(providers, at: destination, currentOrder: order, move: log.record)
        afterReceive()
        // Rejections don't call move. Wait until the bound callback is released, so a late
        // provider completion can't turn a not-yet-received drop into a passing rejection.
        let deadline = ContinuousClock.now + .seconds(3)
        while !isKnownUniquelyReferenced(&log) {
            guard ContinuousClock.now < deadline else { throw CheckFailure(description: "Drop did not finish") }
            try await Task.sleep(for: .milliseconds(5))
        }
        return log.moves
    }

    func opaqueProviderRoundTripsOnce() async throws {
        let drag = SidebarSessionDrag(), order = [UUID(), UUID(), UUID()]
        let id = order[1], type = SidebarSessionDrag.contentType.identifier
        let provider = drag.provider(for: id, in: order)
        try expect(provider.registeredTypeIdentifiers == [type])
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { @Sendable data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? CheckFailure(description: "Missing drag token")) }
            }
        }
        try expect(data.count == 16 && !order.contains { withUnsafeBytes(of: $0.uuid) { Data($0) } == data })
        let copy = NSItemProvider()
        copy.registerDataRepresentation(forTypeIdentifier: type, visibility: .ownProcess) { @Sendable completion in
            completion(data, nil)
            return nil
        }
        let moved = try await drop([copy], on: drag, at: order.count, order: { order })
        try expect(moved == [Move(id: id, offsets: IndexSet(integer: 1), destination: order.count)])
        let replay = try await drop([provider], on: drag, at: 0, order: { order })
        try expect(replay.isEmpty)
    }

    func rejectsInvalidDropsAndForwardsNoOp() async throws {
        let drag = SidebarSessionDrag(), order = [UUID(), UUID(), UUID()]
        let id = order[1]
        for invalid in [[order[0]], order + [order[0]]] {
            let provider = drag.provider(for: id, in: invalid)
            try expect(!provider.hasItemConformingToTypeIdentifier(SidebarSessionDrag.contentType.identifier))
        }
        let stale = drag.provider(for: id, in: order)
        let latest = drag.provider(for: id, in: order)
        let foreign = SidebarSessionDrag().provider(for: id, in: order)
        for (providers, destination, roots) in [
            ([], 0, order), ([NSItemProvider(object: "text" as NSString)], 0, order),
            ([stale], 0, order), ([foreign], 0, order), ([latest, latest], 0, order),
            ([latest], -1, order), ([latest], order.count + 1, order),
            ([latest], 0, Array(order.reversed())) // Same source index, different root order.
        ] {
            let moves = try await drop(providers, on: drag, at: destination, order: { roots })
            try expect(moves.isEmpty)
        }
        let noOp = try await drop([latest], on: drag, at: 2, order: { order })
        try expect(noOp == [Move(id: id, offsets: IndexSet(integer: 1), destination: 2)])
    }

    func revalidatesAfterProviderLoad() async throws {
        let drag = SidebarSessionDrag(), order = [UUID(), UUID(), UUID()]
        let first = drag.provider(for: order[0], in: order)
        var current = order
        let reordered = try await drop([first], on: drag, at: 2, order: { current }) {
            current.swapAt(1, 2)
        }
        try expect(reordered.isEmpty)
        let second = drag.provider(for: order[0], in: order)
        let superseded = try await drop([second], on: drag, at: 2, order: { order }) {
            _ = drag.provider(for: order[0], in: order)
        }
        try expect(superseded.isEmpty)
    }
}
