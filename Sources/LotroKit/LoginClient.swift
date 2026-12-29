import Foundation

public struct Subscription: Sendable, Equatable, Identifiable {
    /// The name the game expects on its command line.
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

/// A password. Nothing outside LotroKit can read it: the app can only hold it, hand it on, and compare it as a whole with another.
/// It's read only in this file, to send it to SSG's login servers, to seal it for saving and to keep it out of the log. `SecretsStayHomeTests` checks that.
/// It isn't `Codable`, nor is anything that holds it, because encoding it would hand the text to anyone.
public struct Password: Sendable, Equatable, ExpressibleByStringLiteral {
    let revealed: String
    public init(_ text: String) { revealed = text }
    public init(stringLiteral text: String) { revealed = text }
    public var isEmpty: Bool { revealed.isEmpty }
}

/// How credentials are saved, inside the sealed box: the same JSON as before `Password` had a type of its own, so older saved passwords still open.
/// Only `SealedCredentials` uses it.
struct StoredCredentials: Codable {
    let username: String, password: String
    init(_ credentials: Credentials) { (username, password) = (credentials.username, credentials.password.revealed) }
    var credentials: Credentials { Credentials(username: username, password: Password(password)) }
}

/// A signed-in account. The ticket is as sensitive as a password, so only LotroKit can read it too.
public struct Session: Sendable {
    let ticket: String
    public let subscriptions: [Subscription]
    public init(ticket: String, subscriptions: [Subscription]) { self.ticket = ticket; self.subscriptions = subscriptions }
}

/// Hides a type's contents from `print`, `dump`, string interpolation and test failures.
protocol Redacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}
extension Redacted {
    public var description: String { "\(Self.self)(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
extension Subscription: Redacted {}
extension Session: Redacted {}
extension Password: Redacted {}

extension ActivityLog {
    public func hide(_ password: Password) { hide([password.revealed]) }
    public func hide(_ session: Session) { hide([session.ticket] + session.subscriptions.flatMap { [$0.id, $0.title] }) }
}

/// The only servers that a password or login ticket is ever sent to: SSG's login servers, over HTTPS.
/// `secured` allows all of lotro.com, which is more than these need.
let loginHosts: Set = ["gls.lotro.com", "gls-bullroarer.lotro.com"]

func loginServer(_ url: URL) throws -> URL {
    let url = try secured(url)
    guard let host = url.host?.lowercased(), loginHosts.contains(host) else { throw ServerError(reason: "Refused an unexpected server address.") }
    return url
}

public enum LoginError: Error, Equatable {
    case rejected(message: String), noSubscription, unreachable, badReply
}

public struct LoginClient: Sendable {
    private let http: any HTTP
    public init(http: any HTTP) { self.http = http }

    public func login(server: URL, username: String, password: Password) async throws -> Session {
        let request = soapRequest(to: try loginServer(server), action: "LoginAccount",
                                  fields: [("username", username), ("password", password.revealed), ("additionalInfo", "")])
        let data: Data
        do {
            (data, _) = try await http.send(request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw LoginError.unreachable
        }
        guard let root = try? XML.parse(data) else { throw LoginError.badReply }
        if let fault = root.text("faultstring") {
            throw LoginError.rejected(message: fault.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
        }
        guard let ticket = root.text("Ticket"), !ticket.isEmpty else { throw LoginError.badReply }
        let subscriptions = root.all("GameSubscription").compactMap { entry -> Subscription? in
            guard entry.text("Game") == "LOTRO", let name = entry.text("Name"), !name.isEmpty else { return nil }
            return Subscription(id: name, title: entry.text("Description") ?? name)
        }
        guard !subscriptions.isEmpty else { throw LoginError.noSubscription }
        return Session(ticket: ticket, subscriptions: subscriptions)
    }
}
