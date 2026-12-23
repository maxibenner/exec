import XCTest
@testable import ExecRemote

@MainActor final class SiteHTTPTests: XCTestCase {
    private let path = "/deck%20one/%E2%9C%93.html"

    func testHostAndRangeValidation() throws {
        func parse(_ host: String, _ range: String, method: String = "GET") throws -> SiteHTTP.Request {
            try SiteHTTP.Request("\(method) \(path)?v=2 HTTP/1.1\r\nHost: \(host)\r\nrange: bytes=\(range)", port: 6543)
        }
        let host = "127.0.0.1:6543"
        for other in ["localhost:6543", "example.org", "127.0.0.1:6544", "\(host)\r\nHost: \(host)"] {
            XCTAssertThrowsError(try parse(other, "0-1"))
        }
        XCTAssertThrowsError(try parse(host, "0-1", method: "POST"))
        XCTAssertEqual(try parse(host, "1-2").path, path)
        XCTAssertEqual(try parse(host, "2-100").interval(size: 5), 2..<5)
        XCTAssertEqual(try parse(host, "2-").interval(size: 5), 2..<5)
        XCTAssertEqual(try parse(host, "-2").interval(size: 5), 3..<5)
        for invalid in ["-0", "3-2", "1-2,3-4", "5-", "-"] {
            XCTAssertThrowsError(try parse(host, invalid).interval(size: 5))
        }
    }

    func testBrowserDisconnectCancelsPendingRead() async throws {
        let started = expectation(description: "Reading an asset"), cancelled = expectation(description: "Stopped reading")
        let server = RemoteSiteServer { request, _, _ in
            if request == nil { return Data("{\"size\":1,\"mime\":\"text/html\",\"path\":\"/index.html\"}\n".utf8) }
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) }
            catch is CancellationError { cancelled.fulfill() }
            throw CancellationError()
        }
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel(); server.stop() }
        let task = client.dataTask(with: try await server.start())
        task.resume()
        let waiting = await XCTWaiter.fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(waiting, .completed)
        task.cancel()
        let finished = await XCTWaiter.fulfillment(of: [cancelled], timeout: 3)
        XCTAssertEqual(finished, .completed)
    }

    func testDedicatedLoopbackOriginsStreamRangesHeadAndErrors() async throws {
        let bytes = Data(repeating: 0xfe, count: 520_000) + Data([0, 10, 255])
        let reader: RemoteSiteServer.Reader = { [path] request, offset, length in
            if request == nil { XCTAssertEqual(length, 0) }
            else if request != path { throw RemoteFailure("Missing", statusCode: 404) }
            XCTAssertLessThanOrEqual(length, 256 * 1024)
            let line = "{\"size\":\(bytes.count),\"mime\":\"text/html\",\"path\":\"\(path)\"}\n"
            return Data(line.utf8) + bytes.dropFirst(Int(offset)).prefix(Int(length))
        }
        let server = RemoteSiteServer(read: reader), second = RemoteSiteServer(read: reader)
        defer { server.stop(); second.stop() }
        let url = try await server.start(), other = try await second.start()
        XCTAssertNotEqual(url.port, other.port)
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(url.path(percentEncoded: true), path)
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (body, response) = try await client.data(from: url)
        XCTAssertEqual(body, bytes)
        XCTAssertEqual(response.mimeType, "text/html")
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let (head, info) = try await client.data(for: request)
        XCTAssertTrue(head.isEmpty)
        XCTAssertEqual(info.expectedContentLength, Int64(bytes.count))
        request.httpMethod = "GET"
        request.setValue("bytes=123-", forHTTPHeaderField: "Range")
        let (part, partial) = try await client.data(for: request)
        XCTAssertEqual(part, bytes.dropFirst(123))
        XCTAssertEqual((partial as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((partial as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes 123-520002/520003")
        request.setValue("bytes=999999-", forHTTPHeaderField: "Range")
        let (_, invalid) = try await client.data(for: request)
        XCTAssertEqual((invalid as? HTTPURLResponse)?.statusCode, 416)
        let (_, missing) = try await client.data(from: url.appending(path: "missing.css"))
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
    }
}
