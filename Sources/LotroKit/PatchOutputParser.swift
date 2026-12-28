import Foundation

public struct PatchProgress: Sendable, Equatable {
    public var filesDone = 0, filesTotal = 0, bytesTotal = 0, dataPatches = 0
    /// Game data is prepared in steps first, then downloaded.
    public var dataDownloaded = 0, stepsDone = 0, stepsTotal = 0
    public var currentFile: String?
    /// True once the patch server has answered a check.
    public var connected = false
    /// True once the patcher has said nothing for a long time while changing the game.
    public var isStuck = false
    public init() {}
}

public enum PatchOutcome: Sendable, Equatable {
    case success(changed: Bool), selfPatch, neverConnected, failed(Message)
}

/// How far a patcher got, from everything it has printed.
struct PatchStage: Equatable {
    enum Activity { case connecting, checking, disconnected, working }
    var activity: Activity
    /// Whether it has already replaced program files, which happens before game data is checked.
    var mayHaveChangedFiles: Bool

    /// Only what's known to be a wait for the patch server counts as one. Anything else may be changing the game.
    init(_ output: String) {
        let output = output.lowercased()
        func isWaiting(for question: String, answer: String) -> Bool {
            guard let asked = output.range(of: question, options: .backwards) else { return false }
            return !output[asked.upperBound...].contains(answer)
        }
        let isDisconnected = output.contains("onnetworkdisconnected")
        if output.contains("self patch") || !output.contains("connecting to ") {
            activity = .working
        } else if !output.contains("checking ") {
            activity = isDisconnected ? .disconnected : .connecting
        } else if isWaiting(for: "checking files...", answer: "files to patch:") || isWaiting(for: "checking data...", answer: "data patches:") {
            activity = isDisconnected ? .disconnected : .checking
        } else {
            activity = .working
        }
        mayHaveChangedFiles = output.contains("downloading ")
    }

    /// How long it may stay silent before it's stopped. One that's changing the game is never stopped without asking.
    var patience: TimeInterval? {
        switch activity {
        case .connecting, .disconnected: 30
        case .checking: 120
        case .working: nil
        }
    }
}

/// Follows `patchclient.dll`'s output. Its exit code is always 0, so this text is the only sign of failure.
public struct PatchOutputParser {
    public enum Mode { case full, filePreview }

    public private(set) var progress = PatchProgress()
    private let mode: Mode
    private var partial = Data()
    private var failure: Message?
    private var connectionFailed = false, selfPatch = false, finished = false
    private var checkedData = false, countingSteps = false
    /// The game data is from another version, one that this patch server can't bring up to date.
    static var dataRefused: Message { "LOTRO's patcher can't update this version of the game data (0x81930003)." }
    /// Remembered apart from the counts, because a later count can be zero.
    private var changed = false

    public init(mode: Mode) { self.mode = mode }

    public mutating func consume(_ data: Data) {
        for byte in data {
            if byte == UInt8(ascii: "\n") {
                read(line: takePartial())
            } else {
                if byte == UInt8(ascii: ".") { countStep() }
                partial.append(byte)
            }
        }
        // Each download prints dots as it goes, so its name is complete before its line is.
        let started = String(decoding: partial, as: UTF8.self)
        if started.hasSuffix(".."), let file = Self.downloadedFile(started) { progress.currentFile = file }
    }

    public mutating func finish() -> PatchOutcome {
        if !partial.isEmpty { read(line: takePartial()) }
        // A preview installs nothing itself, so a helper that may do so matters more than how the preview ended.
        if mode == .filePreview, selfPatch { return .selfPatch }
        if let failure { return .failed(failure) }
        if connectionFailed { return progress.connected ? .failed("The connection to the patch server failed.") : .neverConnected }
        if selfPatch { return .selfPatch }
        guard finished else { return .failed("The patcher stopped before it finished.") }
        return .success(changed: changed)
    }

    /// `Applying 5 forward iterations` is followed by a dot for each step as it's done.
    private mutating func countStep() {
        let line = String(decoding: partial, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("Applying") {
            startSteps(line)
        } else if !line.allSatisfy({ $0 == "." }) {
            return
        }
        if countingSteps { progress.stepsDone += 1 }
    }

    /// Only the line without its dots says how many steps follow, so they aren't added twice.
    private mutating func startSteps(_ line: String) {
        guard let match = line.wholeMatch(of: /Applying (\d+) forward iterations/) else { return }
        progress.stepsTotal += Int(match.1) ?? 0
        countingSteps = true
    }

    private mutating func takePartial() -> String {
        defer { partial.removeAll() }
        return String(decoding: partial, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private mutating func read(line: String) {
        // The patcher's own log messages can land after any text that's waiting for its line to end.
        let line = line.replacing(/(Removing|Renaming) \[.*/, with: "")
        if line.contains("Checking files...") || line.contains("checking data...") { progress.connected = true }
        if let match = line.firstMatch(of: /files to patch: (\d+) bytes to download: (\d+)/) {
            progress.filesTotal = Int(match.1) ?? 0
            changed = changed || progress.filesTotal > 0
            progress.bytesTotal += Int(match.2) ?? 0
        }
        if let match = line.firstMatch(of: /data patches: (\d+) bytes to download: (\d+)/) {
            progress.dataPatches = Int(match.1) ?? 0
            changed = changed || progress.dataPatches > 0
            progress.bytesTotal += Int(match.2) ?? 0
        }
        startSteps(line)
        if line.contains("checking data...") { checkedData = true }
        if let file = Self.downloadedFile(line) {
            progress.currentFile = file
            countingSteps = false
            if checkedData {
                progress.dataDownloaded = min(progress.dataDownloaded + 1, progress.dataPatches)
            } else {
                progress.filesDone = min(progress.filesDone + 1, progress.filesTotal)
            }
        }
        if line.contains("Self patch required") { selfPatch = true }
        if line == (mode == .full ? "All patching complete." : "File patching complete") { finished = true }

        if let match = line.firstMatch(of: /result code: 0x([0-9A-Fa-f]+)/), Int(match.1, radix: 16) != 0 {
            failure = match.1 == "81930003" ? Self.dataRefused : failure ?? Self.explain(line)
        } else if line.lowercased().contains("failed") {
            if !progress.connected, line.lowercased().contains("connect") {
                connectionFailed = true
            } else {
                failure = failure ?? Self.explain(line)
            }
        }
    }

    /// A failed download's line may say only `Failed!`.
    private static func explain(_ line: String) -> Message {
        line.hasPrefix("Downloading") || line == "Failed!"
            ? "A download failed. LOTRO's servers may be having trouble."
            : "LOTRO's patcher reported a problem: \(line)"
    }

    /// `Downloading dpvs.dll....` names a file; `Downloading files:` is a heading.
    private static func downloadedFile(_ line: String) -> String? {
        guard let match = line.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /Downloading (.+?)\.+/) else { return nil }
        return String(match.1)
    }
}
