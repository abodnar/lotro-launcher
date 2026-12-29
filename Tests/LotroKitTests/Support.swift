import Foundation
import Testing
@testable import LotroKit

func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: Bundle.module.resourceURL!.appending(path: "Fixtures/\(name)"))
}

/// Answers requests from a closure, and fails in a cancelled task as `URLSession` does.
final class FakeHTTP: HTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private let answer: @Sendable (URLRequest) throws -> (Int, Data)

    private let headers: @Sendable (URLRequest) -> [String: String]

    init(headers: @escaping @Sendable (URLRequest) -> [String: String] = { _ in [:] }, _ answer: @escaping @Sendable (URLRequest) throws -> (Int, Data)) {
        self.headers = headers
        self.answer = answer
    }

    var requests: [URLRequest] { lock.withLock { recorded } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if Task.isCancelled { throw URLError(.cancelled) }
        lock.withLock { recorded.append(request) }
        let (status, data) = try answer(request)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers(request))!)
    }
}

/// Hands out increasing numbers and remembers recorded ones, from any thread.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    private var values: [Int] = []
    init(from value: Int) { self.value = value }
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
    func record(_ number: Int) { lock.withLock { values.append(number) } }
    var recorded: [Int] { lock.withLock { values } }
}

/// Looks messages up as an app in this language would.
func translated<Output>(into language: String, _ work: () throws -> Output) throws -> Output {
    let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Resources/\(language).lproj").standardizedFileURL
    return try Message.$bundle.withValue(#require(Bundle(url: folder)), operation: work)
}

/// Waits until `done` holds, and says whether it did. Test machines can be very busy, so it gives up only after a minute; a passing test doesn't wait that long.
func eventually(within limit: Duration = .seconds(60), _ done: () throws -> Bool) async throws -> Bool {
    let clock = ContinuousClock(), end = clock.now + limit
    while clock.now < end {
        if try done() { return true }
        try await Task.sleep(for: .milliseconds(25))
    }
    return try done()
}
