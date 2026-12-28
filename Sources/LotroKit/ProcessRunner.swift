import Foundation

public enum GameProcess: Sendable { case none, game, officialLauncher, patcher }

public protocol ProcessRunner: Sendable {
    /// Output goes to `log`, which is read as it grows. The stream ends when the process exits, after a final read.
    /// Cancelling only stops reading; it never stops the process.
    func run(_ executable: URL, _ arguments: [String], directory: URL, log: URL) -> AsyncThrowingStream<Data, any Error>
    func startDetached(_ executable: URL, _ arguments: [String], directory: URL) throws
    /// Whether a patcher that was already running at that time writes to this log, which only one that this app started does.
    func hasPatcher(writingTo log: URL, startedBefore: Date) throws -> Bool
    /// Asks such a patcher to stop. Returns whether there was one.
    func stopPatcher(writingTo log: URL, startedBefore: Date) throws -> Bool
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

/// Finds the patcher that writes to this log in `ps` output (`pid etime command`), but not its self-patch helper or CrossOver's own processes.
/// Holding the log open is what tells it from anyone else's patcher, and from a program that got its process ID later.
func patcherIDs(in list: String, writingTo log: URL, startedBefore: Date, now: Date) -> [pid_t] {
    list.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3, let id = pid_t(parts[0]), let running = secondsRunning(parts[1]) else { return nil }
        let command = parts[2].lowercased()
        // Other commands, such as a shell's, may mention it.
        guard command.hasPrefix(#"c:\windows\syswow64\rundll32.exe patchclient.dll,patch "#) else { return nil }
        // `ps` rounds down to a second.
        return now.addingTimeInterval(-running - 1) <= startedBefore && isOpen(log, by: id) ? id : nil
    }
}

/// Reads `[[days-]hours:]minutes:seconds`.
func secondsRunning(_ text: Substring) -> TimeInterval? {
    let parts = text.split(separator: "-"), clock = (parts.last ?? "").split(separator: ":").map { Int($0) }
    guard (1...2).contains(parts.count), (2...3).contains(clock.count), !clock.contains(nil) else { return nil }
    guard let days = parts.count == 2 ? Int(parts[0]) : 0 else { return nil }
    return TimeInterval(clock.reduce(0) { $0 * 60 + $1! } + days * 86400)
}

/// Whether a running process has this file open.
func isOpen(_ file: URL, by id: pid_t) -> Bool {
    var wanted = stat()
    guard stat(file.path, &wanted) == 0 else { return false }
    let size = MemoryLayout<proc_fdinfo>.stride
    var open = [proc_fdinfo](repeating: .init(), count: max(0, Int(proc_pidinfo(id, PROC_PIDLISTFDS, 0, nil, 0)) / size))
    let count = max(0, Int(proc_pidinfo(id, PROC_PIDLISTFDS, 0, &open, Int32(open.count * size))) / size)
    return open.prefix(count).contains {
        var info = vnode_fdinfo()
        let size = Int32(MemoryLayout<vnode_fdinfo>.size)
        guard $0.proc_fdtype == PROX_FDTYPE_VNODE, proc_pidfdinfo(id, $0.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size else { return false }
        return info.pvi.vi_stat.vst_ino == wanted.st_ino && info.pvi.vi_stat.vst_dev == UInt32(bitPattern: wanted.st_dev)
    }
}

/// When this Mac last woke up, or 1970 if it hasn't slept since it started. If that can't be told, nothing counts as silent.
public func lastWake() -> Date {
    var time = timeval(), size = MemoryLayout<timeval>.size
    guard sysctlbyname("kern.waketime", &time, &size, nil, 0) == 0 else { return .now }
    return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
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

    public func hasPatcher(writingTo log: URL, startedBefore: Date) throws -> Bool {
        try !Self.patchers(writingTo: log, startedBefore: startedBefore).isEmpty
    }

    public func stopPatcher(writingTo log: URL, startedBefore: Date) throws -> Bool {
        try !Self.patchers(writingTo: log, startedBefore: startedBefore).filter { kill($0, SIGTERM) == 0 }.isEmpty
    }

    public func gameProcess() throws -> GameProcess {
        detectGameProcess(try Self.list("command=").split(separator: "\n").map(String.init))
    }

    private static func patchers(writingTo log: URL, startedBefore: Date) throws -> [pid_t] {
        patcherIDs(in: try list("pid=,etime=,command="), writingTo: log, startedBefore: startedBefore, now: .now)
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
