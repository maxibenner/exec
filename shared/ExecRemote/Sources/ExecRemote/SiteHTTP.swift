import Foundation
import Network

/// HTTP/1.x, one request per connection. Never proxy an absolute URI, query,
/// header, cookie or request body to the host. Only the encoded pathname crosses.
enum SiteHTTP {
    static let chunkSize: UInt32 = 256 * 1024
    struct Metadata: Decodable, Equatable {
        let size: UInt64
        let mime: String
        let path: String
    }
    struct Chunk {
        let metadata: Metadata
        let bytes: Data
    }
    struct Failure: Error {
        let status: Int
        var extra = ""
    }

    static func chunk(_ path: String?, offset: UInt64, length: UInt32, read: RemoteSiteServer.Reader) async throws -> Chunk {
        try Task.checkCancellation()
        let data = try await read(path, offset, length)
        try Task.checkCancellation()
        guard let lf = data.firstIndex(of: 10),
              let meta = try? JSONDecoder().decode(Metadata.self, from: data[..<lf]),
              !meta.mime.isEmpty, meta.mime.utf8.allSatisfy({ (32...126).contains($0) }),
              validPath(meta.path), offset <= meta.size,
              data.endIndex - lf - 1 == min(UInt64(length), meta.size - offset) else { throw Failure(status: 502) }
        return Chunk(metadata: meta, bytes: data[(lf + 1)...])
    }

    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.allSatisfy { (33...126).contains($0) && $0 != 35 && $0 != 63 && $0 != 92 }
    }

    struct Request {
        let path: String
        let head: Bool
        let range: String?

        init(_ text: String, port: UInt16) throws {
            let bad = Failure(status: 400)
            let lines = text.components(separatedBy: "\r\n")
            let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { throw bad }
            path = String(parts[1].prefix { $0 != "?" })
            guard validPath(path) else { throw bad }
            var host: String?, range: String?
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                      line[..<colon].utf8.allSatisfy({ (33...126).contains($0) }) else { throw bad }
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch line[..<colon].lowercased() {
                case "host": guard host == nil else { throw bad }; host = value
                case "range": guard range == nil else { throw bad }; range = value
                case "transfer-encoding": throw bad
                case "content-length": guard value == "0" else { throw bad }
                default: break
                }
            }
            guard host == "127.0.0.1:\(port)" else { throw Failure(status: 403) }
            guard parts[0] == "GET" || parts[0] == "HEAD" else { throw Failure(status: 405, extra: "Allow: GET, HEAD\r\n") }
            head = parts[0] == "HEAD"
            self.range = range
        }

        func interval(size: UInt64) throws -> Range<UInt64> {
            guard let range else { return 0..<size }
            let invalid = Failure(status: 416, extra: "Content-Range: bytes */\(size)\r\n")
            guard size > 0, range.prefix(6).lowercased() == "bytes=" else { throw invalid }
            let ends = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count == 2, ends.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { throw invalid }
            if ends[0].isEmpty {
                guard let suffix = UInt64(ends[1]), suffix > 0 else { throw invalid }
                return (size - min(suffix, size))..<size
            }
            guard let first = UInt64(ends[0]), first < size else { throw invalid }
            if ends[1].isEmpty { return first..<size }
            guard let last = UInt64(ends[1]), last >= first else { throw invalid }
            return first..<(min(last, size - 1) + 1)
        }
    }

    static func serve(_ connection: NWConnection, port: UInt16, read: @escaping RemoteSiteServer.Reader) async {
        defer { connection.cancel() }
        do {
            let request = try await receiveRequest(connection, port: port)
            // Race the response against peer shutdown. A cancelled media seek
            // must also wake an outstanding authenticated read, not just sends.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { _ = try? await receive(connection, maximum: 1) }
                group.addTask { await respond(connection, request, read: read) }
                _ = await group.next()
                group.cancelAll()
                connection.cancel()
            }
        } catch { await sendError(connection, error) }
    }

    private static func respond(_ connection: NWConnection, _ request: Request, read: RemoteSiteServer.Reader) async {
        var started = false
        do {
            // Ordinary GETs receive the first chunk and metadata in one trip.
            let first = try await chunk(request.path, offset: 0, length: request.head || request.range != nil ? 0 : chunkSize, read: read)
            let meta = first.metadata, interval = try request.interval(size: meta.size)
            let end = interval.upperBound
            var offset = interval.lowerBound
            let partial = request.range != nil
            let extra = "Accept-Ranges: bytes\r\n" + (partial ? "Content-Range: bytes \(offset)-\(end - 1)/\(meta.size)\r\n" : "")
            let headers = header(partial ? 206 : 200, mime: meta.mime, length: end - offset, extra: extra)
            started = true
            try await send(connection, headers)
            guard !request.head else { return }
            if !first.bytes.isEmpty {
                try await send(connection, first.bytes)
                offset += UInt64(first.bytes.count)
            }
            while offset < end {
                let length = UInt32(min(end - offset, UInt64(chunkSize)))
                let next = try await chunk(request.path, offset: offset, length: length, read: read)
                guard next.metadata == meta else { return } // file changed: close the incomplete response
                try await send(connection, next.bytes)
                offset += UInt64(length)
            }
        } catch {
            if !started { await sendError(connection, error) }
        }
    }

    private static func header(_ status: Int, mime: String, length: UInt64, extra: String) -> Data {
        // Wire reason phrases are ASCII, independent of the device language.
        let reason = status == 200 ? "OK" : (status == 206 ? "Partial Content" : "Error")
        let text = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(mime)\r\nContent-Length: \(length)\r\n" + extra
            + "Cache-Control: no-store\r\nCross-Origin-Resource-Policy: same-origin\r\nConnection: close\r\n\r\n"
        return Data(text.utf8)
    }

    private static func sendError(_ connection: NWConnection, _ error: Error) async {
        let failure = error as? Failure
        let code = failure?.status ?? (error as? RemoteFailure)?.statusCode ?? 502
        let status = (400...599).contains(code) ? code : 502
        try? await send(connection, header(status, mime: "text/plain", length: 0, extra: failure?.extra ?? ""))
    }

    private static func receiveRequest(_ connection: NWConnection, port: UInt16) async throws -> Request {
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            connection.cancel()
        }
        defer { timeout.cancel() }
        var data = Data()
        let limit = 32 * 1024
        while data.count < limit {
            data.append(try await receive(connection, maximum: limit - data.count))
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                guard end.upperBound == data.endIndex, let text = String(data: data[..<end.lowerBound], encoding: .utf8) else {
                    throw Failure(status: 400)
                }
                return try Request(text, port: port)
            }
        }
        throw Failure(status: 431)
    }

    private static func receive(_ connection: NWConnection, maximum: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? URLError(.networkConnectionLost)) }
            }
        }
    }

    private static func send(_ connection: NWConnection, _ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
