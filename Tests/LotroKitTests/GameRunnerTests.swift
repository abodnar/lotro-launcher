import Foundation
import Testing
@testable import LotroKit

/// Reports a scripted series of game processes; the last one repeats.
final class FakeProcesses: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [GameProcess]
    private var starts: [[String]] = []
    init(_ script: [GameProcess]) { self.script = script }
    var started: [[String]] { lock.withLock { starts } }
    func run(_ executable: URL, _ arguments: [String], directory: URL, log: URL) -> AsyncThrowingStream<Data, any Error> { .init { $0.finish() } }
    func startDetached(_ executable: URL, _ arguments: [String], directory: URL) throws { lock.withLock { starts.append(arguments) } }
    func hasPatcher(writingTo log: URL, startedBefore: Date) throws -> Bool { false }
    func stopPatcher(writingTo log: URL, startedBefore: Date) throws -> Bool { false }
    func gameProcess() throws -> GameProcess { lock.withLock { script.count > 1 ? script.removeFirst() : script[0] } }
}

@Suite struct GameRunnerTests {
    let folder = "/B/LOTRO/drive_c/Program Files (x86)/StandingStoneGames/The Lord of the Rings Online"
    let session = Session(ticket: "TICKET", subscriptions: [])
    let subscription = Subscription(id: "SUB 1", title: "")

    func runner(_ script: [GameProcess] = [.none]) -> (GameRunner, FakeProcesses) {
        let processes = FakeProcesses(script)
        let install = GameInstall(wine: URL(filePath: "/wine"), bottleName: "LOTRO", gameFolder: URL(filePath: folder))
        return (GameRunner(install: install, processes: processes) { _ in }, processes)
    }

    func arguments(template: String? = nil, language: GameLanguage = .english, client: GameRunner.Client = .x64, reset: Bool = false) async throws -> [String] {
        let data = try fixture("config.xml"), statusData = try fixture("status.xml")
        var config = try await ServerClient(http: FakeHTTP { _ in (200, data) }).config(at: URL(string: "https://gls.lotro.com/c")!)
        if let template { config = LauncherConfig(["GameClient.WIN32.ArgTemplate": template]) }
        let world = World(id: "Peregrin [RP]", statusURL: URL(string: "https://gls.lotro.com/s")!, chatServer: "64.37.178.11:2900")
        let status = try #require(try await ServerClient(http: FakeHTTP { _ in (200, statusData) }).status(of: world))
        return try runner().0.arguments(config: config, authServer: URL(string: "https://gls.lotro.com/auth")!, world: world, status: status,
                                        session: session, subscription: subscription, language: language, client: client, resetDisplay: reset)
    }

    @Test func buildsTheFullCommand() async throws {
        #expect(try await arguments() == [
            "--bottle", "LOTRO", "--no-gui", "--no-update", "--no-convert", "--workdir", folder,
            "--cx-app", #"C:\Program Files (x86)\StandingStoneGames\The Lord of the Rings Online\x64\lotroclient64.exe"#,
            "-a", "SUB 1", "-h", "64.37.178.11:9004", "--glsticketdirect", "TICKET", "--chatserver", "64.37.178.11:2900",
            "--rodat", "on", "--language", "English", "--gametype", "LOTRO",
            "--authserverurl", "https://gls.lotro.com/gls.authserver/service.asmx", "--glsticketlifetime", "21600",
        ])
    }

    @Test(arguments: [(GameLanguage.german, "DE"), (.french, "FR")]) func startsInTheChosenLanguage(language: GameLanguage, name: String) async throws {
        let arguments = try await arguments(language: language)
        #expect(arguments[arguments.firstIndex(of: "--language")! + 1] == name)
        // Otherwise CrossOver turns the name into the path of the game's own `de` or `fr` folder, and the game starts in English.
        #expect(try #require(arguments.firstIndex(of: "--no-convert")) < #require(arguments.firstIndex(of: "--cx-app")))
    }

    @Test func the32BitClientUsesTheSameTemplate() async throws {
        let arguments = try await arguments(client: .x86)
        #expect(arguments[8] == #"C:\Program Files (x86)\StandingStoneGames\The Lord of the Rings Online\lotroclient.exe"#)
        #expect(arguments.contains("TICKET"))
    }

    @Test func resettingTheDisplayAddsSafeMode() async throws {
        #expect(try await arguments(reset: true).last == "--safe")
        #expect(try await !arguments().contains("--safe"))
    }

    @Test func withoutATemplateOrALoginServerNothingStarts() async throws {
        let world = World(id: "Peregrin [RP]", statusURL: URL(string: "https://gls.lotro.com/s")!, chatServer: "c")
        func arguments(_ config: LauncherConfig, loginServers: [String]) throws -> [String] {
            try runner().0.arguments(config: config, authServer: URL(string: "https://gls.lotro.com/auth")!, world: world,
                                     status: WorldStatus(loginServers: loginServers, queueURLs: [], nowServing: 0), session: session,
                                     subscription: subscription, language: .english, client: .x64, resetDisplay: false)
        }
        let template = LauncherConfig(["GameClient.WIN32.ArgTemplate": "-a {SUBSCRIPTION} -h {LOGIN}"])
        #expect(try arguments(template, loginServers: ["1:9000"]).suffix(4) == ["-a", "SUB 1", "-h", "1:9000"])
        #expect(throws: ServerError.self) { try arguments(LauncherConfig([:]), loginServers: ["1:9000"]) }
        #expect(throws: ServerError.self) { try arguments(template, loginServers: []) }
    }

    /// The game sends the ticket to this address, so it has to be one of SSG's login servers, whatever the settings say.
    @Test func theGameIsToldOnlyAboutSSGsLoginServers() async throws {
        let template = "--glsticketdirect {GLS} --authserverurl {AUTHSERVERURL}"
        func server(_ address: String?) async throws -> String {
            var values = ["GameClient.WIN32.ArgTemplate": template]
            values["GameClient.Arg.authserverurl"] = address
            let world = World(id: "Peregrin [RP]", statusURL: URL(string: "https://gls.lotro.com/s")!, chatServer: "c")
            return try runner().0.arguments(config: LauncherConfig(values), authServer: URL(string: "https://gls.lotro.com/GLS.AuthServer/Service.asmx")!, world: world,
                                            status: WorldStatus(loginServers: ["l"], queueURLs: [], nowServing: 0), session: session, subscription: subscription,
                                            language: .english, client: .x64, resetDisplay: false).last!
        }
        #expect(try await server(nil) == "https://gls.lotro.com/GLS.AuthServer/Service.asmx")
        #expect(try await server("http://GLS-bullroarer.lotro.com/a") == "https://GLS-bullroarer.lotro.com/a")
        for bad in ["http://evil.example/", "https://forums.lotro.com/a", "https://gls.lotro.com:8443/a", "file:///tmp/a"] {
            await #expect(throws: ServerError.self, "\(bad)") { try await server(bad) }
        }
    }

    @Test func anUnknownPlaceholderIsRefused() async throws {
        await #expect(throws: (any Error).self) { try await arguments(template: "-a {SUBSCRIPTION} --new {SOMETHING}") }
    }

    /// Everything comes from its own settings, and nothing from the live servers.
    @Test func startsBullroarerWithItsOwnSettings() async throws {
        let data = try fixture("bullroarer/config.xml"), config = try await ServerClient(http: FakeHTTP { _ in (200, data) }).config(at: URL(string: "https://gls.lotro.com/c")!)
        let world = World(id: "Bullroarer", statusURL: URL(string: "https://gls-bullroarer.lotro.com/s")!, chatServer: "64.37.178.50:2900")
        let arguments = try runner().0.arguments(config: config, authServer: URL(string: "https://gls-bullroarer.lotro.com/auth")!, world: world, status: WorldStatus(loginServers: ["1.2.3.4:9000"], queueURLs: [], nowServing: 0),
                                                 session: session, subscription: subscription, language: .english, client: .x64, resetDisplay: false)
        #expect(Array(arguments[9...]) == [
            "-a", "SUB 1", "-h", "1.2.3.4:9000", "--glsticketdirect", "TICKET", "--chatserver", "64.37.178.50:2900", "--rodat", "on", "--language", "English",
            "--bugurl", "https://help.standingstonegames.com/hc/en-us/requests/new?ticket_form_id=438007&", "--gametype", "LOTRO",
            "--authserverurl", "https://GLS-bullroarer.lotro.com/gls.authserver/service.asmx", "--glsticketlifetime", "21600",
            "--supporturl", "https://tss.lotro.com/TSSTrowser/trowser.aspx", "--supportserviceurl", "https://tss.lotro.com/TSSTrowser/SubmitTicket.asmx",
        ])
    }

    @Test func recognisesWindowsProcesses() {
        #expect(detectGameProcess(["/bin/zsh", #"C:\Program Files (x86)\X\x64\LotroClient64.exe -a S --glsticketdirect T"#]) == .game)
        #expect(detectGameProcess([#"C:\X\lotroclient.exe -a S"#]) == .game)
        #expect(detectGameProcess([#"C:\X\LotroLauncher.exe"#]) == .officialLauncher)
        #expect(detectGameProcess([#"C:\windows\syswow64\rundll32.exe PatchClient.dll,Patch patch.lotro.com:6015"#]) == .patcher)
        #expect(detectGameProcess([#"C:\windows\syswow64\rundll32.exe SelfPatch.dll,Go"#]) == .patcher)
        #expect(detectGameProcess(["/usr/bin/some lotro notes"]) == .none)
    }

    @Test func crossOversOwnLaunchScriptIsNotTheGame() {
        #expect(detectGameProcess([#"/usr/bin/perl /Applications/CrossOver.app/bin/wine --cx-app C:\X\lotroclient64.exe -a S"#]) == .none)
        #expect(detectGameProcess([#"/usr/bin/perl /Applications/CrossOver.app/bin/wine --cx-app C:\windows\syswow64\rundll32.exe patchclient.dll,Patch"#]) == .patcher)
    }

    @Test func crossOversWrapperIsNotTheGame() {
        #expect(detectGameProcess([#"/Applications/CrossOver.app/lib/wine/x86_64-windows/winewrapper.exe --run -- C:\X\lotroclient64.exe -a S"#]) == .none)
    }

    @Test func theMostImportantProcessWins() {
        #expect(detectGameProcess([#"C:\X\LotroLauncher.exe"#, #"C:\X\lotroclient64.exe"#]) == .game)
        #expect(detectGameProcess([#"C:\X\lotroclient64.exe"#, "rundll32.exe patchclient.dll,Patch"]) == .patcher)
    }

    @Test func reportsAGameThatNeverAppears() async throws {
        let (runner, processes) = runner([.none])
        #expect(try await runner.start(["x"]) == .neverAppeared)
        #expect(processes.started == [["x"]])
    }

    @Test func reportsAGameThatExitsEarly() async throws {
        #expect(try await runner([.none, .none, .game, .game, .none]).0.start([]) == .exitedEarly)
    }

    @Test func reportsAGameThatKeepsRunning() async throws {
        #expect(try await runner([.none, .none, .game]).0.start([]) == .running)
    }

    @Test func waitsForTheGameToEnd() async throws {
        let (runner, processes) = runner([.game, .game, .none])
        try await runner.waitUntilGameEnds()
        #expect(try processes.gameProcess() == .none)
    }
}

@Suite struct SystemProcessRunnerTests {
    @Test func streamsOutputUntilTheProcessEnds() async throws {
        let folder = try TemporaryFolder()
        var output = Data()
        let stream = SystemProcessRunner().run(URL(filePath: "/bin/sh"), ["-c", "printf one; sleep 0.4; printf two; pwd >&2"], directory: folder.url, log: folder.url.appending(path: "logs/run.log"))
        for try await chunk in stream { output.append(chunk) }
        let text = String(decoding: output, as: UTF8.self)
        #expect(text.hasPrefix("onetwo"))
        #expect(text.contains(folder.url.lastPathComponent))
    }

    @Test func cancellingLeavesTheProcessRunning() async throws {
        let folder = try TemporaryFolder()
        let marker = folder.url.appending(path: "finished")
        let stream = SystemProcessRunner().run(URL(filePath: "/bin/sh"), ["-c", "echo started; while [ ! -e go ]; do sleep 0.05; done; touch finished"], directory: folder.url, log: folder.url.appending(path: "run.log"))
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let task = Task { for try await _ in stream { signal.yield() } }
        for await _ in started { break }
        task.cancel()
        // Reading ends while the process is still waiting to be told to go on.
        try await task.value
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try Data().write(to: folder.url.appending(path: "go"))
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func aDetachedProgramRunsInItsFolderWithoutBeingWaitedFor() async throws {
        let folder = try TemporaryFolder(), marker = folder.url.appending(path: "finished")
        let clock = ContinuousClock(), start = clock.now
        try SystemProcessRunner().startDetached(URL(filePath: "/bin/sh"), ["-c", "sleep 0.5; pwd > finished"], directory: folder.url)
        #expect(clock.now - start < .milliseconds(400))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(try String(contentsOf: marker, encoding: .utf8).contains(folder.url.lastPathComponent))
    }

    /// With the real list of running programs: a harmless process that looks like the patcher in `ps`, and holds the log open as the patcher does.
    @Test func findsAndStopsOnlyItsOwnPatcher() throws {
        let folder = try TemporaryFolder(), log = folder.url.appending(path: "patcher.log"), other = folder.url.appending(path: "other.log")
        try Data().write(to: log)
        try Data().write(to: other)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-c", #"exec -a 'C:\windows\syswow64\rundll32.exe patchclient.dll,Patch patch.lotro.com:6015' /bin/sleep 30"#]
        process.standardOutput = try FileHandle(forWritingTo: log)
        try process.run()
        defer { process.terminate() }
        let runner = SystemProcessRunner()
        // Wait until `exec` has replaced the shell.
        for _ in 0..<100 {
            if try runner.hasPatcher(writingTo: log, startedBefore: .now) { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(try runner.hasPatcher(writingTo: log, startedBefore: .now))
        #expect(try !runner.hasPatcher(writingTo: other, startedBefore: .now))
        #expect(try !runner.hasPatcher(writingTo: log, startedBefore: .now.addingTimeInterval(-3600)), "It wasn't running an hour ago")
        #expect(try !runner.stopPatcher(writingTo: other, startedBefore: .now))
        #expect(process.isRunning)
        #expect(try runner.stopPatcher(writingTo: log, startedBefore: .now))
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGTERM)
        #expect(try !runner.hasPatcher(writingTo: log, startedBefore: .now))
    }

    @Test func aMissingProgramThrows() async throws {
        let folder = try TemporaryFolder()
        await #expect(throws: (any Error).self) {
            for try await _ in SystemProcessRunner().run(URL(filePath: "/no/such/program"), [], directory: folder.url, log: folder.url.appending(path: "run.log")) {}
        }
    }
}
