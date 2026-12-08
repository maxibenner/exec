import XCTest
@testable import ExecRemote

final class DirectPeerTests: XCTestCase {
    func testFramingRoundTripAcrossUTF8AndSizeBoundaries() throws {
        let chunk = DirectFrames.chunk
        for text in ["", String(repeating: "a", count: chunk - 1) + "🐦", String(repeating: "z", count: DirectFrames.limit)] {
            var packets: [Data] = []
            try DirectFrames.encode(text) { packets.append($0) }
            var reader = DirectFrames()
            for (i, packet) in packets.enumerated() {
                let last = i == packets.count - 1
                XCTAssertEqual(packet.first, last ? 1 : 0)
                XCTAssertLessThanOrEqual(packet.count, chunk + 1)
                XCTAssertEqual(try reader.append(packet), last ? text : nil)
            }
        }
        XCTAssertThrowsError(try DirectFrames.encode(String(repeating: "a", count: DirectFrames.limit + 1)) { _ in XCTFail() })
    }

    func testMalformedAndOversizedChunks() throws {
        var reader = DirectFrames()
        for packet in [Data(), Data([0]), Data([2]), Data([1, 0xff]), Data(repeating: 0, count: DirectFrames.chunk + 2)] {
            XCTAssertThrowsError(try reader.append(packet))
        }
        let more = Data(repeating: 0, count: DirectFrames.chunk + 1)
        for _ in 0..<(DirectFrames.limit / DirectFrames.chunk) { XCTAssertNil(try reader.append(more)) }
        XCTAssertThrowsError(try reader.append(Data([1, 65])))
    }

    func testNativeOfferAndCloseRace() async throws {
        let (peer, sdp) = try await DirectPeer.offer()
        XCTAssertTrue(sdp.contains("m=application"))
        let pending = Task { try await peer.receive() }
        peer.close(); peer.close()
        do { _ = try await pending.value; XCTFail("Reader succeeded after close") } catch { }
        do { try await peer.accept(answer: sdp); XCTFail("Answer accepted after close") } catch { }
    }
}
