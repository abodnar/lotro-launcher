import Foundation
import Testing
@testable import LotroKit

@Suite struct PatchOutputParserTests {
    func parse(_ data: Data, mode: PatchOutputParser.Mode = .full, chunk: Int = .max) -> (PatchOutcome, PatchProgress, files: [String]) {
        var parser = PatchOutputParser(mode: mode), files: [String] = [], rest = data[...]
        while !rest.isEmpty {
            parser.consume(Data(rest.prefix(chunk)))
            rest = rest.dropFirst(chunk)
            if let file = parser.progress.currentFile, files.last != file { files.append(file) }
        }
        return (parser.finish(), parser.progress, files)
    }

    func text(_ lines: String...) -> Data { Data(lines.joined(separator: "\r\n").appending("\r\n").utf8) }

    func failure(_ outcome: PatchOutcome) -> String? {
        if case .failed(let reason) = outcome { reason.shown } else { nil }
    }

    @Test func nothingToDo() throws {
        let (outcome, progress, _) = parse(try fixture("patcher/clone_full.txt"))
        #expect(outcome == .success(changed: false))
        #expect(progress.connected)
    }

    @Test func filesRepaired() throws {
        let (outcome, progress, files) = parse(try fixture("patcher/clone_repair.txt"), chunk: 1)
        #expect(outcome == .success(changed: true))
        #expect(progress.filesTotal == 3)
        #expect(progress.filesDone == 3)
        #expect(progress.bytesTotal == 233864)
        #expect(files == ["en/LOTRO_EULA.html", "lua51.dll", "dpvs.dll"])
    }

    @Test(arguments: ["both_noapply", "data", "data_nohigh"]) func failedDataCheck(name: String) throws {
        #expect(failure(parse(try fixture("patcher/\(name).txt")).0)?.contains("E_NOINTERFACE") == true)
    }

    @Test func aPreviewEndsAfterTheFileCheck() throws {
        let data = try fixture("patcher/files.txt")
        #expect(parse(data, mode: .filePreview).0 == .success(changed: false))
        #expect(failure(parse(data, mode: .full).0) != nil)
    }

    @Test(arguments: ["both_noapply", "clone_full", "clone_repair", "data", "data_nohigh", "files"]) func splitLinesDoNotMatter(name: String) throws {
        let data = try fixture("patcher/\(name).txt")
        let whole = parse(data), split = parse(data, chunk: 1)
        #expect(whole.0 == split.0)
        #expect(whole.1 == split.1)
    }

    @Test func aBadResultCodeIsAFailureEvenIfItClaimsToFinish() {
        let data = text("Checking files...files to patch: 0 bytes to download: 0", "File patching complete", "result code: 0x80004005", "All patching complete.")
        #expect(failure(parse(data).0)?.contains("0x80004005") == true)
    }

    @Test func pendingDataCountsAsAChange() {
        let data = text("Checking files...files to patch: 0 bytes to download: 0", "checking data...data patches: 12 bytes to download: 9000000000", "result code: 0x00000000", "Data patching complete.", "All patching complete.")
        let (outcome, progress, _) = parse(data)
        #expect(outcome == .success(changed: true))
        #expect(progress.dataPatches == 12)
        #expect(progress.bytesTotal == 9_000_000_000)
    }

    @Test(arguments: ["Self patch required. Program will restart.", "Self patch required for apply last file. Program will restart."])
    func selfPatch(line: String) {
        #expect(parse(text("Checking files...files to patch: 1 bytes to download: 5", line)).0 == .selfPatch)
    }

    @Test(arguments: ["Failed to connect to the patch server: E_FAIL(0x80004005)", "Connection to patch server failed error code: 0x80004005"])
    func neverConnected(line: String) {
        #expect(parse(text("Connecting to patch.lotro.com:6015", line)).0 == .neverConnected)
    }

    @Test func losingTheConnectionPartWayIsAFailure() {
        let data = text("Connecting to patch.lotro.com:6015", "Checking files...files to patch: 3 bytes to download: 5", "Connection to patch server failed error code: 0x80004005")
        #expect(failure(parse(data).0) != nil)
    }

    @Test func noOutputIsAFailure() {
        #expect(failure(parse(Data()).0) != nil)
    }

    @Test func aFileThatFailsToDownloadIsAFailure() {
        let data = text("Checking files...files to patch: 1 bytes to download: 5", "Downloading lua51.dll... Failed!", "File patching complete", "All patching complete.")
        #expect(failure(parse(data).0) != nil)
    }

    @Test func reconnectingIsNotBeingOffline() {
        let output = text("Connection to patch server failed", "Checking files...files to patch: 2 bytes to download: 5", "All patching complete.")
        #expect(failure(parse(output).0) != nil)
    }

    @Test func aSecondCountDoesNotHideTheFirst() {
        let output = text("files to patch: 3 bytes to download: 5", "files to patch: 0 bytes to download: 0",
                          "data patches: 2 bytes to download: 5", "data patches: 0 bytes to download: 0", "All patching complete.")
        #expect(parse(output).0 == .success(changed: true))
    }

    /// As recorded with the live game's files and Bullroarer's patch server.
    @Test func dataFromAnotherVersionIsTold() {
        func reason(_ code: String) -> String? {
            failure(parse(text("Checking files...files to patch: 0 bytes to download: 0", "File patching complete", "checking data...Data patch check failed result code: \(code)", "Failed to check data: Unknown result code: \(code)")).0)
        }
        #expect(reason("0x81930003") == PatchOutputParser.dataRefused.english)
        #expect(reason("0x81930006")?.contains("0x81930006") == true)
    }

    @Test func aPreviewReportsASelfPatchEvenIfItFailed() {
        #expect(parse(text("Self patch required.", "Checking files...Failed!"), mode: .filePreview).0 == .selfPatch)
        #expect(failure(parse(text("Self patch required.", "Checking files...Failed!")).0) != nil)
    }

    /// Every state the progress goes through, as the patcher's real output arrives.
    func states(_ name: String) throws -> [PatchProgress] {
        var parser = PatchOutputParser(mode: .full), states: [PatchProgress] = []
        for byte in try fixture("patcher/\(name).txt") {
            parser.consume(Data([byte]))
            if states.last != parser.progress { states.append(parser.progress) }
        }
        #expect(parser.finish() == .success(changed: true))
        return states
    }

    @Test func aRealProgramUpdateCountsEachFile() throws {
        let states = try states("update_programs")
        #expect(states.map(\.filesDone).reduce(into: []) { if $0.last != $1 { $0.append($1) } } == [0, 1, 2, 3, 4])
        #expect(states.last?.filesTotal == 4 && states.last?.dataDownloaded == 0)
    }

    /// The patcher does its steps first, then the downloads. Its own log messages can land in the middle of a line.
    @Test func aRealGameDataUpdateCountsStepsThenDownloads() throws {
        let states = try states("update_data"), last = try #require(states.last)
        #expect(last.stepsDone == 1643 && last.stepsTotal == 1643)
        #expect(last.dataDownloaded == 1622 && last.dataPatches == 1622)
        #expect(last.bytesTotal == 187_186_884)
        #expect(states.allSatisfy { $0.dataDownloaded == 0 || $0.stepsDone == 1643 })
        #expect(!states.contains { $0.currentFile?.contains("[") == true })
    }

    /// Recorded when the download server went away, sent errors, or cut a file short.
    @Test(arguments: ["Downloading client_cell_6.dat-1761Failed!", "Downloading client_cell_6.dat-1767....Failed!", "Failed!"])
    func aFailedDownloadIsExplained(line: String) {
        let output = text("Checking files...files to patch: 0 bytes to download: 0", "Patching data:", line, "Data patching failed result code: 0x80043007")
        #expect(parse(output).0 == .failed("A download failed. LOTRO's servers may be having trouble."))
    }

    @Test func otherFailuresSayWhoReportedThem() {
        let output = text("Checking files...files to patch: 0 bytes to download: 0", "Data patching failed result code: 0x80043007")
        #expect(parse(output).0 == .failed("LOTRO's patcher reported a problem: Data patching failed result code: 0x80043007"))
    }

    @Test func logMessagesDoNotHideTheEnd() {
        let output = text("Checking files...files to patch: 0 bytes to download: 0", #"All patching complete.Removing [C:\PatchClient.1.old]"#, #"Renaming [C:\PatchClient.log] to [C:\PatchClient.1.old]"#)
        #expect(parse(output).0 == .success(changed: false))
    }

    // These cover orders and splits that the recorded updates don't have.

    @Test(arguments: [Int.max, 1, 7]) func gameDataIsCountedAsItGoes(chunk: Int) {
        let output = text("checking data...data patches: 3 bytes to download: 900", "result code: 0x00000000", "Patching data:",
                          "Downloading patch_1.dat........", "Downloading patch_2.dat........", "Applying 5 forward iterations...")
        let progress = parse(output, chunk: chunk).1
        #expect(progress.dataPatches == 3 && progress.dataDownloaded == 2)
        #expect(progress.stepsTotal == 5 && progress.stepsDone == 3)
    }

    @Test func stepsCountBeforeTheirLineEnds() {
        var parser = PatchOutputParser(mode: .full)
        parser.consume(Data("checking data...data patches: 3 bytes to download: 900\r\nApplying 5 forward iterations..".utf8))
        #expect(parser.progress.stepsTotal == 5 && parser.progress.stepsDone == 2)
        parser.consume(Data(".".utf8))
        #expect(parser.progress.stepsTotal == 5 && parser.progress.stepsDone == 3)
    }

    @Test func stepsMayFollowOnTheirOwnLine() {
        let progress = parse(text("Applying 5 forward iterations", "..", ".", "Downloading patch_1.dat....", "...")).1
        #expect(progress.stepsTotal == 5 && progress.stepsDone == 3)
    }

    @Test func programFilesAreNotGameData() {
        let progress = parse(text("Checking files...files to patch: 1 bytes to download: 5", "Downloading lua51.dll....")).1
        #expect(progress.dataDownloaded == 0)
    }
}
