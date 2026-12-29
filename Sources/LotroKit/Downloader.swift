import Foundation

/// For files too big to keep in memory.
public protocol Downloader: Sendable {
    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, DownloadContent)
}

/// What a download sends, as it arrives. However reading it ends, the download ends too: after the last piece, on an error,
/// at a `break` or `throw` in the loop, when the reading task is cancelled, or when the content is let go of without being read.
/// Nothing goes on arriving that nobody reads.
public struct DownloadContent: AsyncSequence, Sendable {
    public typealias Element = Data
    private let stream: AsyncThrowingStream<Data, any Error>
    private let end: @Sendable () -> Void
    /// Ends the download once every copy of the content and every loop over it is gone, even if none of them was read.
    private let unread: Ending

    public init(_ stream: AsyncThrowingStream<Data, any Error>, onEnd end: @escaping @Sendable () -> Void = {}) {
        self.stream = stream
        self.end = end
        unread = Ending(end)
    }

    /// Each loop also ends the download when it's left, even while the content is kept.
    /// It holds `unread` too, because the content itself may be let go of as soon as the loop starts.
    public func makeAsyncIterator() -> Iterator { Iterator(base: stream.makeAsyncIterator(), ending: Ending(end), unread: unread) }

    public struct Iterator: AsyncIteratorProtocol {
        var base: AsyncThrowingStream<Data, any Error>.Iterator
        /// Lives as long as the loop that reads, wherever it leaves.
        let ending: Ending
        let unread: Ending
        public mutating func next() async throws -> Data? { try await base.next() }
    }

    final class Ending: Sendable {
        private let end: @Sendable () -> Void
        init(_ end: @escaping @Sendable () -> Void) { self.end = end }
        deinit { end() }
    }
}

public struct URLSessionDownloader: Downloader {
    public init() {}

    public func open(_ request: URLRequest) async throws -> (HTTPURLResponse, DownloadContent) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        // How long nothing may arrive, not how long a download may take.
        configuration.timeoutIntervalForRequest = 30
        let (content, stream) = AsyncThrowingStream.makeStream(of: Data.self)
        let receiver = Receiver(stream), session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        let task = session.dataTask(with: request)
        stream.onTermination = { _ in task.cancel() }
        session.finishTasksAndInvalidate()
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                receiver.waiting = $0
                task.resume()
            }
        } onCancel: { task.cancel() }
        return (response, DownloadContent(content) { task.cancel() })
    }

    /// `waiting` is set before the task starts, and after that is used only on the session's own queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        var waiting: CheckedContinuation<HTTPURLResponse, any Error>?
        private let stream: AsyncThrowingStream<Data, any Error>.Continuation
        init(_ stream: AsyncThrowingStream<Data, any Error>.Continuation) { self.stream = stream }

        /// Files are only where the list says. A redirect is treated like any other answer that isn't the file.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
            guard let response = response as? HTTPURLResponse else { return .cancel }
            waiting?.resume(returning: response)
            waiting = nil
            return .allow
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { stream.yield(data) }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            waiting?.resume(throwing: error ?? URLError(.badServerResponse))
            waiting = nil
            stream.finish(throwing: error)
        }
    }
}
