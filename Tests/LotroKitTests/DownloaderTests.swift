import Foundation
import Testing
@testable import LotroKit

/// A plain HTTP server on this Mac only. Each connection's request goes to `answer`, which writes the whole reply itself.
final class LoopbackServer: @unchecked Sendable {
    /// One request's connection, closed once `answer` returns.
    struct Connection: Sendable {
        let socket: Int32
        fileprivate let onClose: @Sendable () -> Void

        func send(_ text: String) { send(Data(text.utf8)) }
        func send(_ data: Data) {
            data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let written = Darwin.send(socket, bytes.baseAddress! + sent, bytes.count - sent, 0)
                    if written <= 0 { return }
                    sent += written
                }
            }
        }

        /// Waits for the other side to close the connection, and counts it in `closed` if it does within this time.
        func waitForClose(seconds: Int) {
            var limit = timeval(tv_sec: seconds, tv_usec: 0)
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(socket, &buffer, buffer.count, 0)
                if count == 0 || (count < 0 && errno == ECONNRESET) { return onClose() }
                if count < 0 { return }
            }
        }
    }

    /// What the connections saw, kept apart so that the threads don't hold on to the server.
    private final class Record: @unchecked Sendable {
        let lock = NSLock()
        var heads: [String] = [], closes = 0
    }

    let base: URL
    private let listener: Int32
    private let record = Record()

    /// The first line of each request that came in.
    var requests: [String] { record.lock.withLock { record.heads } }
    /// How many connections the other side closed while `answer` waited for it.
    var closed: Int { record.lock.withLock { record.closes } }

    init(answer: @escaping @Sendable (Connection) -> Void) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var address = sockaddr_in()
        (address.sin_family, address.sin_port, address.sin_addr.s_addr) = (sa_family_t(AF_INET), 0, UInt32(INADDR_LOOPBACK).bigEndian)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) == 0 && getsockname(listener, $0, &size) == 0 }
        }
        try #require(bound && listen(listener, 8) == 0)
        base = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/")!
        let record = record
        Thread.detachNewThread {
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                var on: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread {
                    var head = Data(), byte: UInt8 = 0
                    while !head.ends(with: "\r\n\r\n"), recv(connection, &byte, 1, 0) == 1 { head.append(byte) }
                    let line = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")[0]
                    record.lock.withLock { record.heads.append(line) }
                    answer(Connection(socket: connection) { record.lock.withLock { record.closes += 1 } })
                    close(connection)
                }
            }
        }
    }

    deinit {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

/// Holds a server's thread until the test lets it go on.
final class Gate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    func open() { condition.withLock { isOpen = true; condition.broadcast() } }
    func wait() { condition.withLock { while !isOpen { condition.wait() } } }
}

private extension Data {
    func ends(with text: String) -> Bool { count >= text.utf8.count && suffix(text.utf8.count).elementsEqual(text.utf8) }
}

@Suite struct DownloaderTests {
    let downloader = URLSessionDownloader()

    func read(_ stream: DownloadContent) async throws -> String {
        var all = Data()
        for try await chunk in stream { all.append(chunk) }
        return String(decoding: all, as: UTF8.self)
    }

    @Test func handsOverTheAnswerAndThenItsContentAsItArrives() async throws {
        let server = try LoopbackServer { connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nETag: \"v1\"\r\n\r\nhello")
            Thread.sleep(forTimeInterval: 0.3)
            connection.send("world")
        }
        let (response, content) = try await downloader.open(URLRequest(url: server.base.appending(path: "file.dat")))
        #expect(response.statusCode == 200 && response.value(forHTTPHeaderField: "ETag") == "\"v1\"")
        #expect(try await read(content) == "helloworld")
        #expect(server.requests == ["GET /file.dat HTTP/1.1"])
    }

    @Test func anErrorIsAnAnswerLikeAnyOther() async throws {
        let server = try LoopbackServer { $0.send("HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\n\r\nnope") }
        let (response, content) = try await downloader.open(URLRequest(url: server.base))
        #expect(response.statusCode == 404)
        #expect(try await read(content) == "nope")
    }

    /// Files are only where the list says.
    @Test func aRedirectIsNotFollowed() async throws {
        let server = try LoopbackServer { connection in
            connection.send("HTTP/1.1 302 Found\r\nLocation: /elsewhere.dat\r\nContent-Length: 5\r\n\r\nmoved")
        }
        let (response, content) = try await downloader.open(URLRequest(url: server.base.appending(path: "file.dat")))
        #expect(response.statusCode == 302)
        #expect(try await read(content) == "moved")
        #expect(server.requests == ["GET /file.dat HTTP/1.1"])
    }

    /// Otherwise a file that was cut short would look complete.
    @Test func aConnectionThatIsCutOffIsAnError() async throws {
        let answered = Gate()
        let server = try LoopbackServer { connection in
            // `URLSession` holds the answer back until it has the first 512 bytes.
            connection.send("HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n")
            connection.send(Data(count: 4096))
            // Cut off only once the answer has arrived, so that the reading is what fails.
            answered.wait()
        }
        let (response, content) = try await downloader.open(URLRequest(url: server.base))
        answered.open()
        #expect(response.statusCode == 200)
        await #expect(throws: URLError.self) { try await read(content) }
    }

    @Test func nobodyListeningIsAnError() async throws {
        let address = URL(string: "http://127.0.0.1:\(try freePort())/")!
        await #expect(throws: URLError.self) { try await downloader.open(URLRequest(url: address)) }
    }

    /// Nothing else holds on to the content while it's read, as an optimized build may arrange anyway.
    @Test func contentThatIsOnlyBeingReadIsDownloadedWhole() async throws {
        let piece = Data(repeating: 7, count: 64 * 1024), pieces = 10
        let server = try LoopbackServer { connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Length: \(piece.count * pieces)\r\n\r\n")
            for _ in 0..<pieces {
                connection.send(piece)
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        var count = 0
        for try await chunk in try await downloader.open(URLRequest(url: server.base)).1 { count += chunk.count }
        #expect(count == piece.count * pieces)
    }

    /// A big file that keeps coming, as from a server that sends more than the list says.
    static func endless() throws -> LoopbackServer {
        try LoopbackServer { connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Length: 100000000\r\n\r\n")
            connection.send(Data(count: 64 * 1024))
            connection.waitForClose(seconds: 120)
        }
    }

    /// Sooner than `URLSessionDownloader`'s 30 seconds without anything arriving, which would end a download that nobody ended.
    func waitForClose(_ server: LoopbackServer) async throws {
        #expect(try await eventually(within: .seconds(20)) { server.closed == 1 })
    }

    /// As when `GameDownloads` stops at the listed size. The content is still at hand, but the rest isn't downloaded.
    @Test func leavingTheLoopEndsTheDownload() async throws {
        let server = try Self.endless()
        let (_, content) = try await downloader.open(URLRequest(url: server.base))
        for try await _ in content { break }
        try await waitForClose(server)
        withExtendedLifetime(content) {}
    }

    /// As when `GameDownloads` finds the answer isn't the file, and throws before reading any of it.
    @Test func contentThatIsNeverReadEndsTheDownload() async throws {
        struct Wrong: Error {}
        let server = try Self.endless()
        func fetch() async throws {
            let (response, content) = try await downloader.open(URLRequest(url: server.base))
            guard response.statusCode == 206 else { throw Wrong() }
            for try await _ in content {}
        }
        await #expect(throws: Wrong.self) { try await fetch() }
        try await waitForClose(server)
    }

    @Test func anErrorInTheLoopEndsTheDownload() async throws {
        struct Stop: Error {}
        let server = try Self.endless()
        let (_, content) = try await downloader.open(URLRequest(url: server.base))
        await #expect(throws: Stop.self) { for try await _ in content { throw Stop() } }
        try await waitForClose(server)
        withExtendedLifetime(content) {}
    }

    @Test func cancellingTheReaderEndsTheDownload() async throws {
        let server = try Self.endless()
        let (_, content) = try await downloader.open(URLRequest(url: server.base))
        let (arrived, signal) = AsyncStream.makeStream(of: Void.self)
        let reader = Task { for try await _ in content { signal.yield() } }
        for await _ in arrived { break }
        reader.cancel()
        _ = try? await reader.value
        try await waitForClose(server)
        withExtendedLifetime(content) {}
    }

    @Test func cancellingWhileWaitingForAnAnswerEndsTheRequest() async throws {
        let server = try LoopbackServer { connection in
            connection.waitForClose(seconds: 120)
        }
        let downloader = downloader, request = URLRequest(url: server.base)
        let task = Task { try await downloader.open(request) }
        try #require(try await eventually { !server.requests.isEmpty })
        task.cancel()
        await #expect(throws: URLError.self) { try await task.value }
        try await waitForClose(server)
    }
}
