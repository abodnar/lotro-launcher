import Foundation
import Testing
@testable import LotroKit

@Suite struct ActivityLogTests {
    let folder: TemporaryFolder
    init() throws { folder = try TemporaryFolder() }

    func log(limit: Int = 500_000) -> ActivityLog { ActivityLog(folder: folder.url.appending(path: "Logs"), limit: limit, home: "/Users/frodo") }
    func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    @Test func eachNoteIsOneTimedLine() throws {
        let log = log()
        log.note("one")
        log.note("two\r\nhalves")
        let lines = try text(log.file).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].wholeMatch(of: /\d{4}-\d\d-\d\d \d\d\.\d\d\.\d\d\.\d{3}  one/) != nil)
        #expect(lines[1].hasSuffix("  two halves"))
    }

    @Test func privateValuesAreLeftOut() {
        let log = log()
        log.hide(["Ring", "Ringbearer", ""])
        #expect(log.clean("RINGBEARER has the ring") == "[hidden] has the [hidden]")
        #expect(log.clean(#"/Users/frodo/Library and Z:\Users\frodo\Desktop"#) == #"~/Library and Z:~\Desktop"#)
    }

    @Test func itStaysSmall() throws {
        let log = log(limit: 300)
        for number in 0..<50 { log.note("line \(number)") }
        let new = try text(log.file), old = try text(log.olderFile)
        #expect(new.utf8.count <= 300 && old.utf8.count <= 300)
        #expect(new.contains("line 49") && !new.contains("line 0\n"))
        // Nothing is lost where one file ends and the other begins.
        let numbers = (old + new).split(separator: "\n").compactMap { Int($0.split(separator: " ").last!) }
        #expect(numbers == Array(numbers[0]...49))
    }

    struct Answer: HTTP {
        let status: Int?
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            guard let status else { throw URLError(.timedOut) }
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test(arguments: [(200, nil), (304, nil), (503, "Server error 503 from gls.lotro.com/a/b"), (nil, "No answer from gls.lotro.com/a/b: NSURLErrorDomain -1001")] as [(Int?, String?)])
    func onlyFailedRequestsAreNotedWithoutTheirDetails(status: Int?, line: String?) async throws {
        let log = log()
        _ = try? await NotingHTTP(Answer(status: status)) { log.note($0) }.send(URLRequest(url: URL(string: "https://gls.lotro.com/a/b?ticket=SECRET")!))
        let written = (try? text(log.file)) ?? ""
        if let line { #expect(written.hasSuffix("  \(line)\n")) } else { #expect(written.isEmpty) }
    }

    @Test func repeatedAnswersAreNotedOnlyWhenTheyChange() async throws {
        let log = log(), answers = Counter(from: 0)
        let replies: [(Int, String)] = [(200, "ok"), (503, "x"), (503, "x"), (200, ""), (200, ""), (200, "ok"), (503, "x")]
        let http = NotingHTTP(FakeHTTP { _ in let reply = replies[answers.next()]; return (reply.0, Data(reply.1.utf8)) }, changesOnly: true) { log.note($0) }
        for _ in replies { _ = try await http.send(URLRequest(url: URL(string: "https://gls.lotro.com/a?s=1")!)) }
        let lines = try text(log.file).split(separator: "\n").map { $0.components(separatedBy: "  ").last! }
        #expect(lines == ["Server error 503 from gls.lotro.com/a", "Empty answer from gls.lotro.com/a", "Server error 503 from gls.lotro.com/a"])
    }

    @Test func aReportHasTheLogsAndNothingPrivate() throws {
        let log = log(), logs = "Bottles/LOTRO/drive_c/users/crossover/Local Settings/Application Data/The Lord of the Rings Online"
        log.note("hello")
        log.hide(["Ringbearer"])
        for (name, text) in [
            ("Logs/patcher.log", "from /Users/frodo/x for ringbearer"), ("Logs/Patcher Runs/a failed.log", "Failed!"), ("Backups/state.json", "{}"), ("Account/credentials", "KEY"),
            ("\(logs)/PatchClient.log", "client"), ("\(logs)/SelfPatch.log", "self"), ("\(logs)/lotroclient64.log", "account"), ("\(logs)/LotroLauncher.log", "account"),
        ] { try folder.write(text, to: name) }
        let game = folder.url.appending(path: "Bottles/LOTRO/drive_c/Games/LOTRO")
        let zip = folder.url.appending(path: "report.zip")
        try folder.write("older", to: "report.zip")
        try DiagnosticReport(folder: folder.url, gameFolder: game, log: log, about: "Ringbearer's Mac").save(to: zip)

        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, folder.url.appending(path: "out").path]
        try unzip.run()
        unzip.waitUntilExit()
        let report = folder.url.appending(path: "out/LOTRO Launcher Report")
        let found = try FileManager.default.subpathsOfDirectory(atPath: report.path).filter { $0.contains(".") }.sorted()
        #expect(found == ["About.txt", "LOTRO's own logs/PatchClient.log", "LOTRO's own logs/SelfPatch.log", "Patcher Runs/a failed.log", "activity.log", "patcher.log", "state.json"])
        #expect(try text(report.appending(path: "patcher.log")) == "from ~/x for [hidden]")
        #expect(try text(report.appending(path: "About.txt")) == "[hidden]'s Mac")
    }

    @Test func aReportWorksWithoutAGame() throws {
        let zip = folder.url.appending(path: "report.zip")
        try DiagnosticReport(folder: folder.url, gameFolder: nil, log: log(), about: "x").save(to: zip)
        #expect(FileManager.default.fileExists(atPath: zip.path))
    }
}
