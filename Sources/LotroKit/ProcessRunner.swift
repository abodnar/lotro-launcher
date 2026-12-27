import Foundation

public enum GameProcess: Sendable { case none, game, officialLauncher, patcher }

public protocol ProcessRunner: Sendable {
    /// Output goes to `log`, which is read as it grows. The stream ends when the process exits, after a final read.
    /// Cancelling only stops reading; it never stops the process.
    func run(_ executable: URL, _ arguments: [String], directory: URL, log: URL) -> AsyncThrowingStream<Data, any Error>
    func startDetached(_ executable: URL, _ arguments: [String], directory: URL) throws
    /// Asks the patchers that were already running at that time to stop. Returns whether there were any.
    func stopPatcher(startedBefore: Date) throws -> Bool
    /// Command lines contain the login ticket, so they never leave this layer.
    func gameProcess() throws -> GameProcess
}

func detectGameProcess(_ commands: [String]) -> GameProcess {
    let commands = commands.map { $0.lowercased() }
    if commands.contains(where: { $0.contains("patchclient.dll") || $0.contains("selfpatch.dll") }) { return .patcher }
    // CrossOver's launch script and wrapper name the program too, but aren't the program.
    let programs = commands.filter { !$0.contains("--cx-app") && !$0.contains("winewrapper.exe") }
    if programs.contains(where: { $0.contains("lotroclient64.exe") || $0.contains("lotroclient.exe") }) { return .game }
    if programs.contains(where: { $0.contains("lotrolauncher.exe") }) { return .officialLauncher }
    return .none
}

/// Finds LOTRO's patcher in `ps` output (`pid etime command`), but not its self-patch helper or CrossOver's own processes.
func patcherIDs(in list: String, startedBefore: Date, now: Date) -> [pid_t] {
    list.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let id = pid_t(parts[0]), let running = secondsRunning(parts[1]) else { return nil }
        let command = parts[2].lowercased()
        // Other commands, such as a shell's, may mention it.
        guard command.hasPrefix(#"c:\windows\syswow64\rundll32.exe patchclient.dll,patch "#) else { return nil }
        // `ps` rounds down to a second.
        return now.addingTimeInterval(-running - 1) <= startedBefore ? id : nil
    }
}

/// Reads `[[days-]hours:]minutes:seconds`.
func secondsRunning(_ text: Substring) -> TimeInterval? {
    let parts = text.split(separator: "-"), clock = (parts.last ?? "").split(separator: ":").map { Int($0) }
    guard (1...2).contains(parts.count), (2...3).contains(clock.count), !clock.contains(nil) else { return nil }
    guard let days = parts.count == 2 ? Int(parts[0]) : 0 else { return nil }
    return TimeInterval(clock.reduce(0) { $0 * 60 + $1! } + days * 86400)
}

public struct SystemProcessRunner: ProcessRunner {
    public init() {}

    public func run(_ executable: URL, _ arguments: [String], directory: URL, log: URL) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            let reader = Task.detached {
                do {
                    try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data().write(to: log)
                    let output = try FileHandle(forWritingTo: log), input = try FileHandle(forReadingFrom: log)
                    let process = Self.process(executable, arguments, directory)
                    process.standardOutput = output
                    process.standardError = output
                    try process.run()
                    try output.close()
                    var running = true
                    while running, !Task.isCancelled {
                        running = process.isRunning
                        if let data = try input.readToEnd(), !data.isEmpty { continuation.yield(data) }
                        if running { try? await Task.sleep(for: .milliseconds(200)) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    public func startDetached(_ executable: URL, _ arguments: [String], directory: URL) throws {
        let process = Self.process(executable, arguments, directory)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    public func stopPatcher(startedBefore: Date) throws -> Bool {
        let patchers = patcherIDs(in: try Self.list("pid=,etime=,command="), startedBefore: startedBefore, now: .now)
        patchers.forEach { kill($0, SIGTERM) }
        return !patchers.isEmpty
    }

    public func gameProcess() throws -> GameProcess {
        detectGameProcess(try Self.list("command=").split(separator: "\n").map(String.init))
    }

    private static func list(_ columns: String) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/bin/ps")
        process.arguments = ["-axww", "-o", columns]
        process.standardOutput = pipe
        try process.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { throw ServerError(reason: "The list of running programs couldn't be read.") }
        return String(decoding: data, as: UTF8.self)
    }

    private static func process(_ executable: URL, _ arguments: [String], _ directory: URL) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        return process
    }
}
