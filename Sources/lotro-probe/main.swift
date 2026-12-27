// Live checks run by hand. Never prints a password, ticket, username or subscription name.
import Foundation
import LotroKit

setlinebuf(stdout)

struct ProbeError: Error, CustomStringConvertible { let description: String }

/// Prints the shape of login and queue replies: element names, and values only where they're known to be harmless.
struct ShapePrinter: HTTP {
    let base = URLSessionHTTP()
    var hidden: [String] = []

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await base.send(request)
        let path = request.url?.path.lowercased() ?? ""
        guard path.contains("loginqueue") || path.contains("authserver") else { return (data, response) }
        print("  reply from \(request.url!.lastPathComponent): status \(response.statusCode), \(data.count) bytes")
        guard let root = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever).rootElement() else {
            print("  (not XML)")
            return (data, response)
        }
        show(root, depth: 2)
        return (data, response)
    }

    private func show(_ element: XMLElement, depth: Int) {
        let children = (element.children ?? []).compactMap { $0 as? XMLElement }
        let name = element.localName ?? "?", text = element.stringValue ?? ""
        var line = String(repeating: " ", count: depth) + name
        if children.isEmpty {
            let isNumber = text.wholeMatch(of: /(0x[0-9A-Fa-f]{1,8}|\d{1,8})/) != nil
            if isNumber || ["faultcode", "faultstring", "faultactor", "result"].contains(name) {
                line += ": " + hidden.filter { !$0.isEmpty }.reduce(text) { $0.replacingOccurrences(of: $1, with: "[hidden]", options: .caseInsensitive) }
            } else {
                line += text.isEmpty ? " (empty)" : " (\(text.count) characters, hidden)"
            }
        }
        print(line)
        for child in children { show(child, depth: depth + 2) }
    }
}

func ask(_ prompt: String) throws -> String {
    print(prompt, terminator: " ")
    fflush(stdout)
    guard let line = readLine(), !line.isEmpty else { throw ProbeError(description: "Nothing entered.") }
    return line
}

func credentials() throws -> (String, String) {
    let username = try ask("LOTRO username:")
    guard let raw = getpass("Password (not shown): ") else { throw ProbeError(description: "No password entered.") }
    return (username, String(cString: raw))
}

func findGame() throws -> GameInstall {
    try GameInstall.locate(crossOver: URL(filePath: "/Applications/CrossOver.app"),
                           bottles: URL.applicationSupportDirectory.appending(path: "CrossOver/Bottles"))
}

func chosenWorld(_ worlds: [World]) throws -> World {
    guard CommandLine.arguments.count > 2 else { throw ProbeError(description: "Name a world, such as Peregrin.") }
    guard let world = matchWorld(CommandLine.arguments[2], in: worlds) else { throw ProbeError(description: "No world has that name.") }
    return world
}

func play() async throws {
    let install = try findGame(), processes = SystemProcessRunner()
    guard try processes.gameProcess() == .none else { throw ProbeError(description: "Close the game and the official launcher first.") }
    let client = ServerClient(http: URLSessionHTTP())
    let center = try await client.datacenter(), config = try await client.config(at: center.configURL)
    let world = try chosenWorld(center.worlds)
    guard let status = try await client.status(of: world) else { throw ProbeError(description: "\(world.id) is unavailable.") }
    let (username, password) = try credentials()
    let http = ShapePrinter(hidden: [username, password])

    print("Signing in…")
    let session = try await LoginClient(http: http).login(server: center.authServer, username: username, password: password)
    print("Signed in. LOTRO subscriptions: \(session.subscriptions.count)")
    var subscription = session.subscriptions[0]
    if session.subscriptions.count > 1 {
        let choice = Int(try ask("Which one, 1 to \(session.subscriptions.count)?")) ?? 1
        subscription = session.subscriptions[min(max(choice, 1), session.subscriptions.count) - 1]
    }

    print("Taking a queue number…")
    let queue = LoginQueue(http: http, config: config) { try await Task.sleep(for: $0) }
    try await queue.wait(status: status, session: session, subscription: subscription) { print("  position \($0)") }
    print("Queue passed.")

    let runner = GameRunner(install: install, processes: processes) { try await Task.sleep(for: $0) }
    let arguments = try runner.arguments(config: config, authServer: center.authServer, world: world, status: status, session: session,
                                         subscription: subscription, client: .x64, resetDisplay: false)
    // Runs CrossOver attached, so its own errors can be shown. The app starts it detached.
    let log = FileManager.default.temporaryDirectory.appending(path: "lotro-probe-\(UUID().uuidString).log")
    defer { try? FileManager.default.removeItem(at: log) }
    try Data().write(to: log)
    let output = try FileHandle(forWritingTo: log)
    let process = Process()
    process.executableURL = install.wine
    process.arguments = arguments
    process.currentDirectoryURL = install.gameFolder
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = output
    try process.run()
    print("Starting the game…")

    var last: GameProcess?
    for second in 0..<60 {
        let now = try processes.gameProcess()
        if now != last { print("  \(second)s: \(now)"); last = now }
        if !process.isRunning, process.terminationStatus != 0, now != .game { break }
        try await Task.sleep(for: .seconds(1))
    }
    print(process.isRunning ? "CrossOver's script is still running." : "CrossOver's script exited with code \(process.terminationStatus).")
    let secrets = [session.ticket, subscription.id, username, password]
    let text = secrets.reduce(String(decoding: try Data(contentsOf: log), as: UTF8.self)) { $0.replacingOccurrences(of: $1, with: "[hidden]") }
    print("CrossOver output:\n" + text.split(separator: "\n").suffix(15).map { "  " + $0.prefix(200) }.joined(separator: "\n"))
    print(last == .game ? "The game is running. This tool is done; the game should stay open." : "The game isn't running.")
}

/// Repairs a throwaway clone of the game, to exercise the real patcher without touching the live folder.
/// Another `server` can stand in for SSG's, such as one that never answers.
/// Files in `older`, laid out like the game folder, replace the clone's own first, to give the patcher a real update to do.
func patchClone(server: String? = nil, older: URL? = nil) async throws {
    let install = try findGame(), files = FileManager.default
    let center = try await ServerClient(http: URLSessionHTTP()).datacenter()
    let work = URL.applicationSupportDirectory.appending(path: "LOTRO Launcher Test")
    guard !files.fileExists(atPath: work.path) else { throw ProbeError(description: "Remove \(work.path) first.") }
    try files.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: work) }

    func listing() throws -> [String: String] {
        var result: [String: String] = [:]
        for case let file as URL in files.enumerator(at: install.gameFolder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])! {
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            result[file.path] = "\(values.fileSize ?? 0) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return result
    }

    let before = try listing()
    let clone = work.appending(path: install.gameFolder.lastPathComponent)
    guard clonefile(install.gameFolder.path, clone.path, 0) == 0 else { throw ProbeError(description: "The clone couldn't be made.") }
    var replaced: [String] = []
    if let older {
        for path in try files.subpathsOfDirectory(atPath: older.path) {
            let source = older.appending(path: path), target = clone.appending(path: path)
            guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try? files.removeItem(at: target)
            try files.copyItem(at: source, to: target)
            replaced.append(path)
        }
    } else {
        try files.removeItem(at: clone.appending(path: "lua51.dll"))
    }
    let backups = BackupStore(gameFolder: clone, storage: work.appending(path: "Backups"), note: { print("  [log]", $0) })
    let updater = Updater(install: GameInstall(wine: install.wine, bottleName: install.bottleName, gameFolder: clone), patchServer: server ?? center.patchServer,
                          processes: SystemProcessRunner(), backups: backups, logFolder: work.appending(path: "Logs"), note: { print("  [log]", $0) }) { try await Task.sleep(for: $0) }
    if server != nil {
        print("Result:", try await updater.update { _ in })
        print("Backups:", try backups.current())
        print("Patcher left running:", try SystemProcessRunner().gameProcess())
        print("Live folder unchanged:", try listing() == before)
        return
    }
    if let older {
        func same(_ folder: URL) -> [String] {
            replaced.filter { files.contentsEqual(atPath: clone.appending(path: $0).path, andPath: folder.appending(path: $0).path) }
        }
        let clock = ContinuousClock(), start = clock.now
        print("Older files: \(replaced.count), of which \(same(install.gameFolder).count) are the same as the installed ones")
        let result = try await updater.update { progress in
            print((clock.now - start).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))), "files \(progress.filesDone)/\(progress.filesTotal)",
                  "data \(progress.dataDownloaded)/\(progress.dataPatches)", "steps \(progress.stepsDone)/\(progress.stepsTotal)", "bytes \(progress.bytesTotal)", progress.currentFile ?? "-")
        }
        print("Result:", result)
        let updated = same(install.gameFolder)
        print("Now the same as the installed ones: \(updated.count) of \(replaced.count). Different:", replaced.filter { !updated.contains($0) }.sorted())
        print("Second run:", try await updater.update { _ in })
        print("Restore:", try await updater.restore())
        print("Older files back after restoring: \(same(older).count) of \(replaced.count)")
        print("Live folder unchanged:", try listing() == before)
        return
    }
    print("Update pending:", try await updater.preview())
    print("Result:", try await updater.update { print("  \($0.filesDone)/\($0.filesTotal) files, \($0.bytesTotal) bytes, \($0.currentFile ?? "-")") })
    let same = files.contentsEqual(atPath: clone.appending(path: "lua51.dll").path, andPath: install.gameFolder.appending(path: "lua51.dll").path)
    print("Restored file identical:", same)
    print("Second run:", try await updater.update { _ in })
    print("Restore:", try await updater.restore())
    print("File missing again after restoring:", !files.fileExists(atPath: clone.appending(path: "lua51.dll").path))
    print("Live folder unchanged:", try listing() == before)
}

do {
    switch CommandLine.arguments.dropFirst().first {
    case "worlds":
        let client = ServerClient(http: URLSessionHTTP())
        for world in try await client.datacenter().worlds {
            print(world.id, try await client.status(of: world) == nil ? "unavailable" : "available")
        }
    case "login":
        let center = try await ServerClient(http: URLSessionHTTP()).datacenter()
        let (username, password) = try credentials()
        do {
            let session = try await LoginClient(http: ShapePrinter(hidden: [username, password])).login(server: center.authServer, username: username, password: password)
            print("Signed in. LOTRO subscriptions: \(session.subscriptions.count)")
        } catch LoginError.rejected { print("Rejected, as shown above.") }
    case "loading-screens":
        // Into an empty folder, never the game's.
        let http = URLSessionHTTP(), client = ServerClient(http: http), clock = ContinuousClock()
        let work = URL.temporaryDirectory.appending(path: "lotro-probe-\(UUID().uuidString)"), game = work.appending(path: "Game")
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let config = try await client.config(at: try await client.datacenter().configURL)
        let screens = LoadingScreens(http: http, gameFolder: game, backups: BackupStore(gameFolder: game, storage: work.appending(path: "Backups")), records: work.appending(path: "records.json"))
        for name in ["First run", "Second run"] {
            let start = clock.now, count = try await screens.refresh(list: URL(string: config["URL.DownloadFilesList"]!)!)
            print("\(name): \(count) replaced,", (clock.now - start).formatted(.units(allowed: [.milliseconds])))
        }
        let installed = try findGame().gameFolder.appending(path: "raw/en/logo"), new = game.appending(path: "raw/en/logo")
        let names = try FileManager.default.contentsOfDirectory(atPath: new.path)
        print("Same as the installed ones:", names.count { FileManager.default.contentsEqual(atPath: new.appending(path: $0).path, andPath: installed.appending(path: $0).path) }, "of", names.count)
    case "patch-old":
        guard let folder = CommandLine.arguments.dropFirst(2).first else { throw ProbeError(description: "Name a folder of older game files.") }
        try await patchClone(older: URL(filePath: folder))
    case "times":
        // How long each part of opening the launcher takes, apart from the update check.
        let client = ServerClient(http: URLSessionHTTP()), clock = ContinuousClock()
        func timed<T>(_ name: String, _ work: () async throws -> T) async rethrows -> T {
            let start = clock.now
            defer { print(name, (clock.now - start).formatted(.units(allowed: [.milliseconds]))) }
            return try await work()
        }
        let center = try await timed("worlds") { try await client.datacenter() }
        let config = try await timed("settings") { try await client.config(at: center.configURL) }
        for world in center.worlds { _ = await timed("  \(world.id)") { try? await client.status(of: world) } }
        _ = try await timed("news") { try await URLSession.shared.data(from: URL(string: config["URL.NewsFeed"]!.replacing("{lang}", with: "en"))!) }
        _ = try await timed("running programs") { try SystemProcessRunner().gameProcess() }
    case "play": try await play()
    case "touchid":
        // The first run saves a made-up password; the second, after a rebuild, unlocks the same one and cleans up.
        let folder = URL.applicationSupportDirectory.appending(path: "LOTRO Launcher Touch ID Test")
        let store = EnclaveCredentialStore(folder: folder), made = Credentials(username: "example", password: "made-up password")
        let isFirstRun = store.savedUsername() == nil
        if isFirstRun { try store.save(made); print("Saved a made-up password.") }
        let same = try await store.unlock(reason: "unlock a made-up password") == made
        print(same ? "Unlocked: it matches." : "Unlocked, but it doesn't match.")
        if !isFirstRun { try FileManager.default.removeItem(at: folder); print("Cleaned up.") }
    case "patch-clone": try await patchClone(server: CommandLine.arguments.dropFirst(2).first)
    case "detect":
        while true { print(try SystemProcessRunner().gameProcess()); try await Task.sleep(for: .seconds(1)) }
    default: print("Usage: lotro-probe worlds | login | play <world> | patch-clone [server] | patch-old <folder> | loading-screens | times | touchid | detect")
    }
} catch LoginError.rejected {
    // The server's message could repeat the username.
    print("Stopped: the sign-in was rejected.")
    exit(1)
} catch {
    print("Stopped: \(error)")
    exit(1)
}
