import Foundation

/// For files too big to keep in memory.
public protocol Downloader: Sendable {
    /// Cancelling the task that reads the content ends the download.
    func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>)
}

public struct URLSessionDownloader: Downloader {
    public init() {}

    public func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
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
        return (response, content)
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
