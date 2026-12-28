import Foundation
import Synchronization

/// One timed line for each thing the app does, so a problem can be explained afterwards. It never leaves the Mac by itself.
public final class ActivityLog: Sendable {
    let file: URL, olderFile: URL
    private let limit: Int
    private let home: String
    private let hidden = Mutex<Set<String>>([])
    private let writing = Mutex(())

    /// Once the file reaches `limit` bytes it becomes the older one, so both together stay under twice that.
    public init(folder: URL, limit: Int = 500_000, home: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        file = folder.appending(path: "activity.log")
        olderFile = folder.appending(path: "activity.old.log")
        self.limit = limit
        self.home = home
    }

    /// Keeps these out of everything written from now on. No caller should pass them, but an error message might repeat one.
    public func hide(_ values: [String]) {
        hidden.withLock { $0.formUnion(values.filter { !$0.isEmpty }) }
    }

    /// Takes out hidden values, and the person's name from paths.
    public func clean(_ text: String) -> String {
        var text = text
        for value in hidden.withLock({ $0.sorted { $0.count > $1.count } }) {
            text = text.replacingOccurrences(of: value, with: "[hidden]", options: .caseInsensitive)
        }
        for path in [home, home.replacing("/", with: "\\")] {
            text = text.replacingOccurrences(of: path, with: "~", options: .caseInsensitive)
        }
        return text
    }

    /// Problems with the log itself are ignored, because they mustn't stop an update.
    public func note(_ text: String) {
        let line = "\(timestamp(.now))  \(clean(text).split(whereSeparator: \.isNewline).joined(separator: " "))\n"
        writing.withLock { _ in
            let files = FileManager.default
            try? files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = try? files.attributesOfItem(atPath: file.path)[.size] as? Int, size + line.utf8.count > limit {
                try? files.removeItem(at: olderFile)
                try? files.moveItem(at: file, to: olderFile)
            }
            if !files.fileExists(atPath: file.path) { files.createFile(atPath: file.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }
}

/// Sorts by time, and works in a file name.
func timestamp(_ date: Date) -> String {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
    return format.string(from: date)
}

/// Notes requests that fail. Only the server and path are written: the rest may hold a ticket.
public struct NotingHTTP: HTTP {
    private let http: any HTTP
    private let note: @Sendable (String) -> Void
    /// The last problem at each address, for requests that are repeated.
    private let last: LastProblems?

    /// With `changesOnly`, a problem is noted only when it's new, and empty answers count as one.
    public init(_ http: any HTTP, changesOnly: Bool = false, note: @escaping @Sendable (String) -> Void) {
        self.http = http
        last = changesOnly ? LastProblems() : nil
        self.note = note
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let address = (request.url?.host() ?? "?") + (request.url?.path() ?? "")
        do {
            let answer = try await http.send(request)
            if answer.1.statusCode >= 400 { report("Server error \(answer.1.statusCode) from \(address)", request) }
            else { report(last != nil && answer.0.isEmpty ? "Empty answer from \(address)" : nil, request) }
            return answer
        } catch {
            let problem = error as NSError
            if !(error is CancellationError), problem.code != NSURLErrorCancelled { report("No answer from \(address): \(problem.domain) \(problem.code)", request) }
            throw error
        }
    }

    private func report(_ problem: String?, _ request: URLRequest) {
        let isNew = last?.replace(with: problem, at: request.url) ?? true
        if let problem, isNew { note(problem) }
    }

    private final class LastProblems: Sendable {
        private let problems = Mutex<[URL?: String]>([:])
        /// Returns whether it's a different one.
        func replace(with problem: String?, at url: URL?) -> Bool {
            problems.withLock { problems in
                defer { problems[url] = problem }
                return problems[url] != problem
            }
        }
    }
}
