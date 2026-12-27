import Foundation

public struct Subscription: Sendable, Equatable, Identifiable {
    /// The name the game expects on its command line.
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

/// A signed-in account. The ticket is as sensitive as a password.
public struct Session: Sendable {
    public let ticket: String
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

public enum LoginError: Error, Equatable {
    case rejected(message: String), noSubscription, unreachable, badReply
}

public struct LoginClient: Sendable {
    private let http: any HTTP
    public init(http: any HTTP) { self.http = http }

    public func login(server: URL, username: String, password: String) async throws -> Session {
        let request = soapRequest(to: try secured(server), action: "LoginAccount",
                                  fields: [("username", username), ("password", password), ("additionalInfo", "")])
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
