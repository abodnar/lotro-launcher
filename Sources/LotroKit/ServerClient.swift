import Foundation

public protocol HTTP: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Never follows a redirect of a POST, so a password or ticket can't be sent on. Others stay on SSG's servers, over HTTPS.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    /// Set only for what's sent to SSG's test server.
    private let exception: TestServerCertificate?
    init(exception: TestServerCertificate? = nil) { self.exception = exception }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let exception, exception.covers(challenge.protectionSpace.host), challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        // A certificate that's in order takes the usual way.
        if SecTrustEvaluateWithError(trust, nil) { return (.performDefaultHandling, nil) }
        guard let accepted = await exception.accepted(trust) else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: accepted))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
        guard task.originalRequest?.httpMethod != "POST", let url = request.url.flatMap({ try? secured($0) }) else { return nil }
        var request = request
        request.url = url
        return request
    }
}

public struct URLSessionHTTP: HTTP {
    private let session: URLSession

    public init() { self.init(exception: nil) }

    /// For SSG's test server, whose certificate has expired. Any other server is checked as usual.
    public static var testServer: URLSessionHTTP { URLSessionHTTP(exception: TestServerCertificate()) }

    init(exception: TestServerCertificate?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration, delegate: RedirectGuard(exception: exception), delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, response)
        } catch let error as URLError where error.code == .cancelled && !Task.isCancelled {
            // Nobody cancelled it. That's what `URLSession` says about a certificate that was refused here.
            throw URLError(.serverCertificateUntrusted)
        }
    }
}

public struct World: Sendable, Hashable, Identifiable {
    /// The world's display name, such as `Peregrin [RP]`.
    public let id: String
    public let statusURL: URL
    public let chatServer: String

    public init(id: String, statusURL: URL, chatServer: String) {
        self.id = id
        self.statusURL = statusURL
        self.chatServer = chatServer
    }
}

public struct WorldStatus: Sendable, Equatable {
    public let loginServers: [String]
    /// Private addresses that SSG expects back as form values. Never connect to them.
    public let queueURLs: [String]
    public let nowServing: Int

    public init(loginServers: [String], queueURLs: [String], nowServing: Int) {
        self.loginServers = loginServers
        self.queueURLs = queueURLs
        self.nowServing = nowServing
    }
}

public struct Datacenter: Sendable {
    public let worlds: [World]
    public let authServer: URL
    public let patchServer: String
    public let configURL: URL

    public init(worlds: [World], authServer: URL, patchServer: String, configURL: URL) {
        self.worlds = worlds
        self.authServer = authServer
        self.patchServer = patchServer
        self.configURL = configURL
    }
}

public struct LauncherConfig: Sendable {
    private let values: [String: String]
    public init(_ values: [String: String]) { self.values = values }
    public subscript(key: String) -> String? { values[key] }
}

public struct ServerError: Error, Equatable {
    public let reason: Message
    public init(reason: Message) { self.reason = reason }
}

public struct ServerClient: Sendable {
    static let datacenterService = URL(string: "https://gls.lotro.com/GLS.DataCenterServer/Service.asmx")!
    static let testService = URL(string: "https://\(TestServerCertificate.host)/GLS.DataCenterServer/Service.asmx")!
    private let http: any HTTP, service: URL

    public init(http: any HTTP) { (self.http, service) = (http, Self.datacenterService) }

    /// Asks SSG's test server, Bullroarer, for its own list. It takes `URLSessionHTTP.testServer` to get an answer.
    public init(testServer http: any HTTP) { (self.http, service) = (http, Self.testService) }

    public func datacenter() async throws -> Datacenter {
        let request = soapRequest(to: service, action: "GetDatacenters", fields: [("game", "LOTRO")])
        let root = try XML.parse(try await fetch(request))
        guard let center = root.all("Datacenter").first(where: { $0.text("Name") == "LOTRO" }) ?? root.all("Datacenter").first,
              let auth = center.text("AuthServer").flatMap(URL.init(string:)),
              let config = center.text("LauncherConfigurationServer").flatMap(URL.init(string:)),
              let patch = center.text("PatchServer"), !patch.isEmpty
        else { throw ServerError(reason: "The server list couldn't be read.") }
        let worlds = center.all("World").compactMap { element -> (Int, World)? in
            guard let name = element.text("Name"), let status = element.text("StatusServerUrl").flatMap(URL.init(string:)) else { return nil }
            let world = World(id: name, statusURL: status, chatServer: element.text("ChatServerUrl") ?? "")
            return (element.text("Order").flatMap { Int($0) } ?? .max, world)
        }
        guard !worlds.isEmpty else { throw ServerError(reason: "The server list has no worlds.") }
        return Datacenter(worlds: worlds.sorted { $0.0 < $1.0 }.map(\.1), authServer: try secured(auth), patchServer: patch, configURL: try secured(config))
    }

    /// `nil` when the world is unavailable, which the server reports as an empty reply, or lets in only SSG's staff. An error, or anything else without
    /// login servers, counts as that too, because nobody can play there. Throws if there's no answer at all.
    public func status(of world: World) async throws -> WorldStatus? {
        let (data, response) = try await http.send(URLRequest(url: try secured(world.statusURL)))
        guard response.statusCode == 200, !data.isEmpty, let root = try? XML.parse(data) else { return nil }
        func list(_ name: String) -> [String] { (root.text(name) ?? "").split(separator: ";").map(String.init) }
        let servers = list("loginservers")
        guard !servers.isEmpty, !Self.isForStaffOnly(root.text("allow_billing_role") ?? "") else { return nil }
        return WorldStatus(loginServers: servers, queueURLs: list("queueurls"), nowServing: root.text("nowservingqueuenumber").flatMap(hexadecimal) ?? 0)
    }

    /// Bullroarer between its tests, and any world near the end of maintenance, runs on but admits only these. When players may enter, there are other roles as well.
    private static let staff: Set<String> = ["SSGEmployee", "TurbineEmployee", "TurbineVIP", "TurbineExec", "EnterLockedWorld"]

    /// Without any roles, or with an unknown one, nobody is kept out, so a change by SSG can't stop people from playing.
    private static func isForStaffOnly(_ roles: String) -> Bool {
        let admitted = Set(roles.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return !admitted.isEmpty && admitted.isSubset(of: staff)
    }

    public func config(at url: URL) async throws -> LauncherConfig {
        let root = try XML.parse(try await fetch(URLRequest(url: try secured(url))))
        var values: [String: String] = [:]
        for entry in root.all("add") {
            guard let key = entry.attribute(forName: "key")?.stringValue, let value = entry.attribute(forName: "value")?.stringValue, !value.isEmpty else { continue }
            values[key] = value
        }
        return LauncherConfig(values)
    }

    private func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await http.send(request)
        guard response.statusCode == 200 else { throw ServerError(reason: "The LOTRO server answered with error \(response.statusCode).") }
        return data
    }
}

func soapRequest(to url: URL, action: String, fields: [(String, String)]) -> URLRequest {
    let body = fields.map { "<\($0.0)>\(XML.escape($0.1))</\($0.0)>" }.joined()
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.setValue("\"http://www.turbine.com/SE/GLS/\(action)\"", forHTTPHeaderField: "SOAPAction")
    request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?><soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body><\(action) xmlns="http://www.turbine.com/SE/GLS">\(body)</\(action)></soap:Body></soap:Envelope>
        """.utf8)
    return request
}

/// Parses SSG's `0x0000A1E6` style numbers.
func hexadecimal(_ text: String) -> Int? {
    text.lowercased().hasPrefix("0x") ? Int(text.dropFirst(2), radix: 16) : nil
}

/// For requests the app makes itself: upgrades to HTTPS and refuses any host outside `lotro.com`.
public func secured(_ url: URL) throws -> URL {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
          let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = parts.host?.lowercased(), host == "lotro.com" || host.hasSuffix(".lotro.com"),
          parts.port == nil, parts.user == nil
    else { throw ServerError(reason: "Refused an unexpected server address.") }
    parts.scheme = "https"
    guard let result = parts.url else { throw ServerError(reason: "Refused an unexpected server address.") }
    return result
}

/// Finds a world by name, with or without a tag such as `[RP]`.
public func matchWorld(_ name: String, in worlds: [World]) -> World? {
    func plain(_ text: String) -> String { text.prefix { $0 != "[" }.trimmingCharacters(in: .whitespaces).lowercased() }
    return worlds.first { $0.id == name } ?? worlds.first { plain($0.id) == plain(name) }
}
