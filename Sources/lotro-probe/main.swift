// Live checks run by hand. Never prints a password, ticket, username or subscription name.
import Foundation
import LotroKit
import Synchronization

setlinebuf(stdout)

struct ProbeError: Error, CustomStringConvertible { let description: String }

/// Prints the shape of login and queue replies: element names, and values only where they're known to be harmless.
struct ShapePrinter: HTTP {
    let base = URLSessionHTTP()
    /// Used only to take secrets out of what's printed. Nothing is written to it.
    let hidden: ActivityLog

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
                line += ": " + hidden.clean(text)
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

func credentials() throws -> (String, Password) {
    let username = try ask("LOTRO username:")
    guard let raw = getpass("Password (not shown): ") else { throw ProbeError(description: "No password entered.") }
    return (username, Password(String(cString: raw)))
}

/// Takes the username and password out of printed text. It's an activity log that nothing is written to.
func secrets(_ username: String, _ password: Password) -> ActivityLog {
    let log = ActivityLog(folder: URL.temporaryDirectory.appending(path: "lotro-probe-unused"))
    log.hide([username])
    log.hide(password)
    return log
}

/// How long a ticket can still be renewed, both the first one and one from a renewal. Signs in once, and never plays.
func measureTickets() async throws {
    let center = try await ServerClient(http: URLSessionHTTP()).datacenter(), client = LoginClient(http: URLSessionHTTP())
    let (username, password) = try credentials()
    let hidden = secrets(username, password)
    let first = try await client.login(server: center.authServer, username: username, password: password), start = Date.now
    hidden.hide(first)
    let second = try await client.renew(first, server: center.authServer)
    hidden.hide(second)
    print("Signed in, and renewed once. Leave this open and the Mac awake. It ends by itself, after 25 hours at most. Control-C stops it.")
    // Only sleep from doing nothing is prevented. Closing the lid still pauses the measurement, but the ages stay right.
    let awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Measuring how long a sign-in lasts")
    defer { ProcessInfo.processInfo.endActivity(awake) }
    var alive = [("first ticket", first), ("renewed ticket", second)]
    for minutes in [1, 5, 10, 20, 30, 45, 60, 90] + stride(from: 120, through: 1500, by: 30) {
        while Date.now < start.addingTimeInterval(Double(minutes) * 60) { try await Task.sleep(for: .seconds(5)) }
        for (name, session) in alive {
            let age = Int(Date.now.timeIntervalSince(start) / 60)
            do {
                hidden.hide(try await client.renew(session, server: center.authServer))
                print("\(age) min: \(name) still good")
            } catch LoginError.rejected(let message) {
                print("\(age) min: \(name) refused: \(hidden.clean(message))")
                alive.removeAll { $0.0 == name }
            } catch { print("\(age) min: \(name) not tested: \(error)") }
        }
        if alive.isEmpty { return }
    }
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
    let hidden = secrets(username, password), http = ShapePrinter(hidden: hidden)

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
                                         subscription: subscription, language: .english, client: .x64, resetDisplay: false)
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
    hidden.hide(session)
    let text = hidden.clean(String(decoding: try Data(contentsOf: log), as: UTF8.self))
    print("CrossOver output:\n" + text.split(separator: "\n").suffix(15).map { "  " + $0.prefix(200) }.joined(separator: "\n"))
    print(last == .game ? "The game is running. This tool is done; the game should stay open." : "The game isn't running.")
}

/// The size and date of every file, to show that a folder wasn't changed.
func listing(_ folder: URL) throws -> [String: String] {
    var result: [String: String] = [:]
    for case let file as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])! {
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        result[file.path] = "\(values.fileSize ?? 0) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }
    return result
}

/// Makes a throwaway clone of the game in a work folder, which the caller deletes, and lists the live folder as it was before.
func cloneGame() throws -> (install: GameInstall, clone: URL, work: URL, before: [String: String]) {
    let install = try findGame(), work = URL.applicationSupportDirectory.appending(path: "LOTRO Launcher Test")
    guard !FileManager.default.fileExists(atPath: work.path) else { throw ProbeError(description: "Remove \(work.path) first.") }
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    do {
        let before = try listing(install.gameFolder), clone = work.appending(path: install.gameFolder.lastPathComponent)
        guard clonefile(install.gameFolder.path, clone.path, 0) == 0 else { throw ProbeError(description: "The clone couldn't be made.") }
        return (install, clone, work, before)
    } catch {
        try? FileManager.default.removeItem(at: work)
        throw error
    }
}

/// Repairs a throwaway clone of the game, to exercise the real patcher without touching the live folder.
/// Another `server` can stand in for SSG's, such as one that never answers.
/// Files in `older`, laid out like the game folder, replace the clone's own first, to give the patcher a real update to do.
func patchClone(server: String? = nil, older: URL? = nil) async throws {
    let files = FileManager.default, center = try await ServerClient(http: URLSessionHTTP()).datacenter()
    let (install, clone, work, before) = try cloneGame()
    defer { try? files.removeItem(at: work) }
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
    let updater = Updater(install: GameInstall(wine: install.wine, bottleName: install.bottleName, gameFolder: clone), patchServer: server ?? center.patchServer, language: .english,
                          processes: SystemProcessRunner(), backups: backups, logFolder: work.appending(path: "Logs"), note: { print("  [log]", $0) }) { try await Task.sleep(for: $0) }
    if server != nil {
        print("Result:", try await updater.update { _ in })
        print("Backups:", try backups.current())
        print("Patcher left running:", try SystemProcessRunner().gameProcess())
        print("Live folder unchanged:", try listing(install.gameFolder) == before)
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
        print("Live folder unchanged:", try listing(install.gameFolder) == before)
        return
    }
    print("Update pending:", try await updater.preview())
    print("Result:", try await updater.update { print("  \($0.filesDone)/\($0.filesTotal) files, \($0.bytesTotal) bytes, \($0.currentFile ?? "-")") })
    let same = files.contentsEqual(atPath: clone.appending(path: "lua51.dll").path, andPath: install.gameFolder.appending(path: "lua51.dll").path)
    print("Restored file identical:", same)
    print("Second run:", try await updater.update { _ in })
    print("Restore:", try await updater.restore())
    print("File missing again after restoring:", !files.fileExists(atPath: clone.appending(path: "lua51.dll").path))
    print("Live folder unchanged:", try listing(install.gameFolder) == before)
}

/// Changes the language of a throwaway clone from English and back, with the app's own code and the real patcher.
/// If 50 MB or more still have to be downloaded, that's cancelled partway and taken up again. Downloads stay in `cache`, for the next run.
func languageClone(_ language: GameLanguage, cache: URL) async throws {
    let http = URLSessionHTTP(), files = FileManager.default, clock = ContinuousClock()
    let center = try await ServerClient(http: http).datacenter(), config = try await ServerClient(http: http).config(at: center.configURL)
    let (install, clone, work, before) = try cloneGame()
    defer { try? files.removeItem(at: work) }
    let pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, note: @Sendable (String) -> Void = { print("  [log]", $0) }
    let backups = BackupStore(gameFolder: clone, storage: work.appending(path: "Backups"), note: note)
    let languages = LanguageFiles(server: URLSessionDownloader(), processes: SystemProcessRunner(), gameFolder: clone, staging: cache, backups: backups,
                                  freeSpace: { try freeSpace(on: work) }, keepsDownloads: true, note: note, pause: pause)

    func sizes() throws -> [String: String] {
        try listing(clone).reduce(into: [:]) { $0[$1.key.replacing(clone.path + "/", with: "")] = String($1.value.split(separator: " ")[0]) }
    }
    /// Says what the patcher did, and which files came, went or changed size.
    func update(_ name: String, _ language: GameLanguage) async throws {
        let updater = Updater(install: GameInstall(wine: install.wine, bottleName: install.bottleName, gameFolder: clone), patchServer: center.patchServer, language: language,
                              processes: SystemProcessRunner(), backups: backups, logFolder: work.appending(path: "Logs"), note: note, pause: pause)
        let start = clock.now, old = try sizes(), space = try freeSpace(on: work), last = Mutex(PatchProgress())
        let result = try await updater.update { progress in last.withLock { $0 = progress } }, end = last.withLock { $0 }
        print("\(name): \(result) in", (clock.now - start).formatted(.units(allowed: [.seconds])),
              "- files \(end.filesTotal), data patches \(end.dataPatches), bytes \(end.bytesTotal), space used \(space - (try freeSpace(on: work)))")
        let new = try sizes()
        print("  new or another size:", new.filter { old[$0.key] != $0.value }.map { "\($0.key) \(old[$0.key] ?? "-") -> \($0.value)" }.sorted())
        print("  gone:", old.keys.filter { new[$0] == nil }.sorted(), "languages:", GameLanguage.installed(in: clone).map(\.name))
    }
    func remove(_ plan: LanguagePlan) throws {
        let full = Set(try sizes().keys)
        print("Removed \(plan.from.name): \(try languages.remove(plan)) files, exactly the listed ones:", full.subtracting(try sizes().keys) == Set(plan.leftovers))
    }

    try await update("English, as installed", .english)
    let plan = try await languages.plan(from: .english, to: language, config: config)
    print("To download: \(plan.downloadSize) bytes. To remove: \(plan.leftovers.count) files")
    let original = try listing(clone)
    func downloaded() throws -> Int { try listing(cache).values.reduce(0) { $0 + (Int($1.split(separator: " ")[0]) ?? 0) } }
    let here = try downloaded()
    if plan.downloadSize - here >= 50_000_000 {
        let first = Task { try await languages.install(plan) { _ in } }
        while try downloaded() < here + 25_000_000 { try await Task.sleep(for: .milliseconds(200)) }
        first.cancel()
        do { try await first.value; print("Finished before it could be cancelled") } catch { print("Cancelled:", error, "- clone unchanged:", try listing(clone) == original) }
    }
    let start = clock.now
    try await languages.install(plan) { _ in }
    print("Added in", (clock.now - start).formatted(.units(allowed: [.seconds])))
    let added = try listing(clone)
    print("Files that were there before unchanged:", original.allSatisfy { added[$0.key] == $0.value || (try? files.contentsOfDirectory(atPath: $0.key)) != nil })
    print("Taken for \(language.name) before the patcher ran:", languages.isPatched(plan))
    do { try languages.remove(plan); print("English was removed too early!") } catch { print("English can't be removed yet:", error) }

    try await update("Update in \(language.name)", language)
    print("Taken for \(language.name) now:", languages.isPatched(plan))
    try await update("Second run", language)
    try remove(plan)
    try await update("Without English", language)

    // English comes from the live folder here, which saves downloading it.
    for path in plan.leftovers {
        guard clonefile(install.gameFolder.appending(path: path).path, clone.appending(path: path).path, 0) == 0 else { throw ProbeError(description: "\(path) couldn't be copied.") }
    }
    let back = try await languages.plan(from: language, to: .english, config: config)
    print("Back to English, to download: \(back.downloadSize) bytes. Taken for English:", languages.isPatched(back))
    try await update("Back to English", .english)
    print("Taken for English now:", languages.isPatched(back))
    try remove(back)
    try await update("Without \(language.name)", .english)
    print("Live folder unchanged:", try listing(install.gameFolder) == before)
    print("Patcher left running:", try SystemProcessRunner().gameProcess())
}

/// Damages one data file of a throwaway clone, and repairs it with the app's own code and the real patcher. In the end, that file is deleted.
/// SSG's originals are taken from `originals` if they're there by name, and downloaded otherwise. They're only read.
func repairClone(_ name: String, originals: URL?) async throws {
    let http = URLSessionHTTP(), files = FileManager.default, clock = ContinuousClock()
    let center = try await ServerClient(http: http).datacenter(), config = try await ServerClient(http: http).config(at: center.configURL)
    let (install, clone, work, before) = try cloneGame()
    defer { try? files.removeItem(at: work) }
    let pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, note: @Sendable (String) -> Void = { print("  [log]", $0) }
    let processes = SystemProcessRunner(), backups = BackupStore(gameFolder: clone, storage: work.appending(path: "Backups"), note: note), language = GameLanguage.english
    let data = GameData(server: URLSessionDownloader(), processes: processes, gameFolder: clone, staging: work.appending(path: "Repair Files"), records: work.appending(path: "Game Files.json"),
                        backups: backups, freeSpace: { try freeSpace(on: work) }, note: note, pause: pause)
    let updater = Updater(install: GameInstall(wine: install.wine, bottleName: install.bottleName, gameFolder: clone), patchServer: center.patchServer, language: language,
                          processes: processes, backups: backups, logFolder: work.appending(path: "Logs"), note: note, pause: pause)
    func check(_ names: [String]? = nil) async throws -> GameDataReport { try await data.check(names, language, config) { _, _ in } }
    func timed<T>(_ step: String, _ run: () async throws -> T) async rethrows -> T {
        let start = clock.now, result = try await run()
        print("\(step):", result, "after", (clock.now - start).formatted(.units(allowed: [.seconds])))
        return result
    }

    _ = await timed("Missing in the clone") { await data.missing(language, config) }
    _ = try await timed("All files of the clone") { try await check() }
    let file = clone.appending(path: name), handle = try FileHandle(forUpdating: file)
    try handle.seek(toOffset: 0x160)
    let root = (try handle.read(upToCount: 4) ?? Data()).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    try handle.seek(toOffset: root)
    try handle.write(contentsOf: Data(count: 2460))
    try handle.close()
    let report = try await timed("Its first table filled with zeros") { try await check([name]) }
    guard !report.damaged.isEmpty else { throw ProbeError(description: "The damage wasn't found.") }

    let plan = try await data.plan(report.damaged, language, config)
    print("To replace: \(plan.names), \(plan.downloadSize) bytes")
    for (name, place) in data.waitingPlaces(plan) {
        guard let original = originals?.appending(path: name), files.fileExists(atPath: original.path) else { continue }
        try files.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: original, to: place)
    }
    let old = try listing(clone)
    _ = try await timed("Replaced") { try await data.install(plan) { _ in } }
    let new = try listing(clone)
    print("Other files changed:", old.filter { new[$0.key] != $0.value }.keys.map { URL(filePath: $0).lastPathComponent }.filter { !plan.names.contains($0) && $0 != clone.lastPathComponent })
    print("If the app ended now:", try backups.recover())
    _ = try await timed("Update") { try await updater.update(isRepair: true) { _ in } }
    _ = await timed("Missing") { await data.missing(language, config) }
    _ = try await timed("New files") { try await check(plan.names) }
    try data.finishRepair()
    print("Backups:", try backups.current())
    _ = try await timed("Second run") { try await updater.update { _ in } }
    _ = try await timed("All files") { try await check() }

    try files.removeItem(at: file)
    _ = try await timed("Update without \(name)") { try await updater.update(isRepair: data.hasLostFiles(language)) { _ in } }
    _ = await timed("Missing") { await data.missing(language, config) }
    print("Live folder unchanged:", try listing(install.gameFolder) == before)
    print("Patcher left running:", try processes.gameProcess())
}

/// Sets up Bullroarer as the app does, with its real servers, download and patcher, then deletes all of it. Nobody signs in, and the game isn't started.
/// The folder is beside the app's own, because it has to be on the same disk as the game. It's always deleted, also after Control-C, or by the next run.
func bullroarer() async throws {
    let install = try findGame(), processes = SystemProcessRunner(), files = FileManager.default, clock = ContinuousClock()
    let work = URL.applicationSupportDirectory.appending(path: "LOTRO Launcher Bullroarer Test")
    func waitForPatcher() async throws {
        if try processes.gameProcess() == .patcher { print("Waiting for the patcher to finish…") }
        while try processes.gameProcess() == .patcher { await Task.detached { try? await Task.sleep(for: .seconds(1)) }.value }
    }
    guard try processes.gameProcess() == .none else { throw ProbeError(description: "Close the game and the official launcher first.") }
    if (try? files.attributesOfItem(atPath: work.path)) != nil { try files.removeItem(at: work); print("Deleted what an earlier run left behind.") }
    let before = try listing(install.gameFolder), space = try freeSpace(on: install.gameFolder)
    let pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, note: @Sendable (String) -> Void = { print("  [log]", $0) }
    let client = ServerClient(testServer: URLSessionHTTP.testServer), center = try await client.datacenter(), config = try await client.config(at: center.configURL)
    print("Worlds:", center.worlds.map(\.id), "version:", config["Game.Version"] ?? "?", "open:", try await client.status(of: center.worlds[0]) != nil)
    let own = BullroarerFiles(normal: install, normalBackups: BackupStore(gameFolder: install.gameFolder, storage: work.appending(path: "Backups"), note: note), storage: work,
                              server: URLSessionDownloader(), processes: processes, logFolder: work.appending(path: "Logs"), freeSpace: { try freeSpace(on: work) }, note: note, pause: pause)

    @Sendable func run() async throws {
        func timed<T>(_ step: String, _ work: () async throws -> T) async rethrows -> T {
            let start = clock.now, result = try await work()
            print("\(step):", result, "after", (clock.now - start).formatted(.units(allowed: [.minutes, .seconds])))
            return result
        }
        guard let plan = try await own.plan(config) else { throw ProbeError(description: "There's nothing to download.") }
        print("To download: \(plan.downloadSize) bytes. Free space needed: \(plan.spaceNeeded) bytes. The game would start as", try own.install.windowsPath("x64/lotroclient64.exe"))
        let last = Mutex(0)
        try await timed("Downloaded and put in") {
            try await own.install(plan, config) { done in
                let percent = done * 100 / max(plan.fullSize, 1)
                if last.withLock({ let isNew = percent > $0; $0 = max($0, percent); return isNew }) { print("  \(percent) %") }
            }
        }
        guard case .updated = try await timed("Update", { try await own.update(center.patchServer) { _ in } }) else { throw ProbeError(description: "The update should have changed something.") }
        print("Missing:", await own.missing(config))
        try own.finish()
        _ = try await timed("Second run") { try await own.update(center.patchServer) { _ in } }
        print("Missing:", await own.missing(config), "- to download now:", try await own.plan(config)?.downloadSize ?? 0, "- state:", try own.state())
        print("Size as the app says it: \(own.size()) bytes")
        try await timed("Deleted") { try own.delete() }
        print("Anything left:", own.exists)
    }

    let task = Task { try await run() }
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    interrupt.setEventHandler { print("Stopping. The files are deleted first."); task.cancel() }
    interrupt.resume()
    let result = await task.result
    // Deleting the folder under a patcher would only make it write new files.
    try await waitForPatcher()
    if files.fileExists(atPath: work.path) { try files.removeItem(at: work) }
    print("Test folder gone:", !files.fileExists(atPath: work.path), "- normal game unchanged:", try listing(install.gameFolder) == before, "- free space changed by:", try freeSpace(on: install.gameFolder) - space)
    try result.get()
}

/// Reads the data files in a folder, or else the installed game's, and changes nothing.
func checkFiles(in folder: URL?) async throws {
    let folder = try folder ?? findGame().gameFolder, processes = SystemProcessRunner(), clock = ContinuousClock(), start = clock.now
    func guardGame() throws { guard try processes.gameProcess() == .none else { throw ProbeError(description: "Close the game and the official launcher first.") } }
    try guardGame()
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("client_") && ["dat", "datx"].contains($0.pathExtension) }
    let damaged = await withTaskGroup(of: String.self) { group in
        var waiting = files.sorted { $0.path < $1.path }[...], damaged = 0
        func next() { if let file = waiting.popFirst() { group.addTask { "\(file.lastPathComponent): \(describeDataFile(file))" } } }
        for _ in 0..<4 { next() }
        for await line in group {
            print(line)
            if line.contains("DAMAGED") { damaged += 1 }
            next()
        }
        return damaged
    }
    try guardGame()
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    print("\(files.count) files, \(damaged) damaged,", (clock.now - start).formatted(.units(allowed: [.seconds])), "and at most \(usage.ru_maxrss >> 20) MB of memory")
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
            let session = try await LoginClient(http: ShapePrinter(hidden: secrets(username, password))).login(server: center.authServer, username: username, password: password)
            print("Signed in. LOTRO subscriptions: \(session.subscriptions.count)")
        } catch LoginError.rejected { print("Rejected, as shown above.") }
    case "ticket": try await measureTickets()
    case "loading-screens":
        // Into an empty folder, never the game's.
        let http = URLSessionHTTP(), client = ServerClient(http: http), clock = ContinuousClock()
        let work = URL.temporaryDirectory.appending(path: "lotro-probe-\(UUID().uuidString)"), game = work.appending(path: "Game")
        try FileManager.default.createDirectory(at: game, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let config = try await client.config(at: try await client.datacenter().configURL)
        let screens = LoadingScreens(http: http, gameFolder: game, backups: BackupStore(gameFolder: game, storage: work.appending(path: "Backups")), records: work.appending(path: "records.json"))
        for name in ["First run", "Second run"] {
            let start = clock.now, count = try await screens.refresh(list: URL(string: config["URL.DownloadFilesList"]!)!, language: .english)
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
        _ = try await timed("news") { try await URLSessionHTTP().send(URLRequest(url: URL(string: config["URL.NewsFeed"]!.replacing("{lang}", with: "en"))!)) }
        _ = try await timed("running programs") { try SystemProcessRunner().gameProcess() }
    case "play": try await play()
    case "touchid":
        // The first run saves a made-up password; the second, after a rebuild, unlocks the same one and cleans up.
        let folder = URL.applicationSupportDirectory.appending(path: "LOTRO Launcher Touch ID Test")
        let store = EnclaveCredentialStore(folder: folder), made = Credentials(username: "example", password: "made-up password")
        let earlier = store.accounts().first
        let account = try earlier ?? store.save(made)
        if earlier == nil { print("Saved a made-up password.") }
        let same = try await store.unlock(account, reason: "unlock a made-up password") == made
        print(same ? "Unlocked: it matches." : "Unlocked, but it doesn't match.")
        if earlier != nil { try FileManager.default.removeItem(at: folder); print("Cleaned up.") }
    case "patch-clone": try await patchClone(server: CommandLine.arguments.dropFirst(2).first)
    case "language-clone":
        guard let language = CommandLine.arguments.dropFirst(2).first.flatMap(GameLanguage.init(rawValue:)), language != .english, let cache = CommandLine.arguments.dropFirst(3).first else {
            throw ProbeError(description: "Name a language, de or fr, and a folder to keep the downloads in.")
        }
        try await languageClone(language, cache: URL(filePath: cache))
    case "repair-clone":
        guard let name = CommandLine.arguments.dropFirst(2).first, name.wholeMatch(of: /client_\w+\.datx?/) != nil else { throw ProbeError(description: "Name a data file, such as client_cell_6.dat.") }
        try await repairClone(name, originals: CommandLine.arguments.dropFirst(3).first.map { URL(filePath: $0) })
    case "bullroarer": try await bullroarer()
    case "test-server":
        // Only public information, and nobody signs in.
        let address = URL(string: "https://GLS-bullroarer.lotro.com/launcher/br_lotro/lotrolauncher.server.config.xml")!
        for (name, http) in [("With the usual rules", URLSessionHTTP()), ("With the exception", .testServer), ("Once more", .testServer)] {
            do { print("\(name):", try await http.send(URLRequest(url: address)).1.statusCode) } catch { print("\(name): refused,", (error as NSError).domain, (error as NSError).code) }
        }
    case "check-files": try await checkFiles(in: CommandLine.arguments.dropFirst(2).first.map { URL(filePath: $0) })
    case "detect":
        while true { print(try SystemProcessRunner().gameProcess()); try await Task.sleep(for: .seconds(1)) }
    default: print("Usage: lotro-probe worlds | login | ticket | play <world> | patch-clone [server] | patch-old <folder> | language-clone de|fr <folder> | repair-clone <file> [folder] | check-files [folder] | bullroarer | test-server | loading-screens | times | touchid | detect")
    }
} catch LoginError.rejected {
    // The server's message could repeat the username.
    print("Stopped: the sign-in was rejected.")
    exit(1)
} catch {
    print("Stopped: \(error)")
    exit(1)
}
