import Foundation

public struct GameRunner: Sendable {
    public enum Client: String, Sendable, CaseIterable {
        case x64, x86
        var program: String { self == .x64 ? "x64/lotroclient64.exe" : "lotroclient.exe" }
    }
    public enum StartResult: Sendable, Equatable { case running, neverAppeared, exitedEarly }

    private let install: GameInstall
    private let processes: any ProcessRunner
    private let pause: @Sendable (Duration) async throws -> Void

    public init(install: GameInstall, processes: any ProcessRunner, pause: @escaping @Sendable (Duration) async throws -> Void) {
        self.install = install
        self.processes = processes
        self.pause = pause
    }

    public func arguments(config: LauncherConfig, authServer: URL, world: World, status: WorldStatus, session: Session,
                          subscription: Subscription, language: GameLanguage, client: Client, resetDisplay: Bool) throws -> [String] {
        // SSG provides one template, which the official launcher uses for both clients.
        guard let template = config["GameClient.WIN32.ArgTemplate"], let login = status.loginServers.first else {
            throw ServerError(reason: "The game's start settings are missing.")
        }
        // The game sends the ticket here, so it has to be one of SSG's login servers too.
        // It also goes to the world's own login server, `{LOGIN}`. That's an address and port from SSG's status reply, which came over HTTPS from lotro.com.
        let ticketServer = try loginServer(config["GameClient.Arg.authserverurl"].flatMap(URL.init(string:)) ?? authServer)
        let values = [
            "{SUBSCRIPTION}": subscription.id,
            "{LOGIN}": login,
            "{GLS}": session.ticket,
            "{CHAT}": world.chatServer,
            "{LANG}": language.gameName,
            "{AUTHSERVERURL}": ticketServer.absoluteString,
            "{GLSTICKETLIFETIME}": config["GameClient.Arg.glsticketlifetime"] ?? "21600",
        ]
        // Split first, so a value containing a space stays one argument.
        let filled = try template.split(separator: " ").map { part -> String in
            if let value = values[String(part)] { return value }
            // Bullroarer's template has these too, and its settings have their values.
            if ["{BUGURL}", "{SUPPORTURL}", "{SUPPORTSERVICEURL}"].contains(part), let value = config["GameClient.Arg." + part.dropFirst().dropLast().lowercased()] { return value }
            guard !part.contains("{") else { throw ServerError(reason: "SSG changed how the game starts. Use the official launcher for now.") }
            return String(part)
        }
        return try command(for: client.program) + filled + (resetDisplay ? ["--safe"] : [])
    }

    public func start(_ arguments: [String]) async throws -> StartResult {
        try processes.startDetached(install.wine, arguments, directory: install.gameFolder)
        var waited = 0
        while try processes.gameProcess() != .game {
            guard waited < 60 else { return .neverAppeared }
            waited += 1
            try await pause(.seconds(1))
        }
        for _ in 0..<10 {
            try await pause(.seconds(1))
            if try processes.gameProcess() != .game { return .exitedEarly }
        }
        return .running
    }

    public func waitUntilGameEnds() async throws {
        while try processes.gameProcess() == .game { try await pause(.seconds(2)) }
    }

    public func openOfficialLauncher() throws {
        try processes.startDetached(install.wine, try command(for: "LotroLauncher.exe"), directory: install.gameFolder)
    }

    /// Without `--no-convert`, CrossOver turns an argument that names a file in the game folder into its path.
    /// `DE` and `FR` do, because of the folders `de` and `fr`, and the game then starts in English.
    private func command(for program: String) throws -> [String] {
        ["--bottle", install.bottleName, "--no-gui", "--no-update", "--no-convert", "--workdir", install.gameFolder.path, "--cx-app", try install.windowsPath(program)]
    }
}
