import Foundation
import Testing
@testable import LotroKit

private func body(_ request: URLRequest) -> String { String(decoding: request.httpBody ?? Data(), as: UTF8.self) }

@Suite struct LoginClientTests {
    let server = URL(string: "https://gls.lotro.com/GLS.AuthServer/Service.asmx")!

    func reply(_ subscriptions: [(game: String, name: String)]) -> Data {
        let list = subscriptions.map { "<GameSubscription><Game>\($0.game)</Game><Name>\($0.name)</Name><Description>Account of \($0.name)</Description></GameSubscription>" }.joined()
        return Data("""
            <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body><LoginAccountResponse xmlns="http://www.turbine.com/SE/GLS"><LoginAccountResult><Subscriptions>\(list)</Subscriptions><Ticket>TICKET+/=</Ticket></LoginAccountResult></LoginAccountResponse></soap:Body></soap:Envelope>
            """.utf8)
    }

    @Test func sendsTheCredentialsUnchanged() async throws {
        let answer = reply([("LOTRO", "SUB1")])
        let http = FakeHTTP { _ in (200, answer) }
        _ = try await LoginClient(http: http).login(server: server, username: "someone", password: #"a&b<c>"d"#)
        let request = try #require(http.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "SOAPAction") == "\"http://www.turbine.com/SE/GLS/LoginAccount\"")
        let sent = try XML.parse(request.httpBody!)
        #expect(sent.text("username") == "someone")
        #expect(sent.text("password") == #"a&b<c>"d"#)
        #expect(sent.text("additionalInfo") == "")
    }

    @Test func keepsOnlyLOTROSubscriptions() async throws {
        let answer = reply([("DDO", "SUBD"), ("LOTRO", "SUB1")])
        let session = try await LoginClient(http: FakeHTTP { _ in (200, answer) }).login(server: server, username: "a", password: "b")
        #expect(session.ticket == "TICKET+/=")
        #expect(session.subscriptions == [Subscription(id: "SUB1", title: "Account of SUB1", standing: .unknown)])
    }

    /// The words are the ones in SSG's own launcher.
    @Test(arguments: [("Active", Subscription.Standing.active), ("VIP", .active), ("notVIP", .active), ("Suspended", .suspended), ("Expired", .expired),
                      ("ExpiredTrial", .expiredTrial), ("Banned", .banned), (" Banned ", .banned), ("Something new", .unknown), ("", .unknown)])
    func theStateOfASubscriptionIsRead(word: String, standing: Subscription.Standing) async throws {
        let answer = Data("<r><GameSubscription><Game>LOTRO</Game><Name>S</Name><Status>\(word)</Status></GameSubscription><Ticket>T</Ticket></r>".utf8)
        let session = try await LoginClient(http: FakeHTTP { _ in (200, answer) }).login(server: server, username: "a", password: "b")
        #expect(session.subscriptions.map(\.standing) == [standing] && session.subscriptions[0].canPlay == (standing != .banned))
    }

    @Test func aTicketIsRenewedWithoutThePassword() async throws {
        let answer = Data("<e><RefreshTicketResponse><RefreshTicketResult>NEW+/=</RefreshTicketResult></RefreshTicketResponse></e>".utf8)
        let http = FakeHTTP { _ in (200, answer) }, old = Session(ticket: "OLD&1", subscriptions: [Subscription(id: "S", title: "")])
        let new = try await LoginClient(http: http).renew(old, server: server)
        #expect(new.ticket == "NEW+/=" && new.subscriptions == old.subscriptions)
        let request = try #require(http.requests.first)
        #expect(request.value(forHTTPHeaderField: "SOAPAction") == "\"http://www.turbine.com/SE/GLS/RefreshTicket\"")
        #expect(try XML.parse(request.httpBody!).text("ticket") == "OLD&1")
        await #expect(throws: ServerError.self) { try await LoginClient(http: http).renew(old, server: URL(string: "https://forums.lotro.com/a")!) }
        #expect(http.requests.count == 1)
    }

    @Test func aTicketThatCannotBeRenewedIsToldFromAConnectionProblem() async throws {
        let old = Session(ticket: "OLD", subscriptions: []), fault = Data("<e><Fault><faultstring>Expired</faultstring></Fault></e>".utf8)
        await #expect(throws: LoginError.rejected(message: "Expired")) { try await LoginClient(http: FakeHTTP { _ in (500, fault) }).renew(old, server: server) }
        await #expect(throws: LoginError.unreachable) { try await LoginClient(http: FakeHTTP { _ in throw URLError(.timedOut) }).renew(old, server: server) }
        for reply in ["Down", "<e/>", "<e><RefreshTicketResult></RefreshTicketResult></e>"] {
            await #expect(throws: LoginError.badReply) { try await LoginClient(http: FakeHTTP { _ in (200, Data(reply.utf8)) }).renew(old, server: server) }
        }
    }

    @Test func anAccountWithoutLOTROIsReported() async throws {
        let answer = reply([("DDO", "SUBD")])
        await #expect(throws: LoginError.noSubscription) {
            try await LoginClient(http: FakeHTTP { _ in (200, answer) }).login(server: server, username: "a", password: "b")
        }
    }

    @Test func aFaultCarriesTheFirstLineOfItsMessage() async throws {
        let fault = Data("<soap:Envelope xmlns:soap=\"http://schemas.xmlsoap.org/soap/envelope/\"><soap:Body><soap:Fault><faultcode>BIS</faultcode><faultstring>No such account\n-- No such account</faultstring></soap:Fault></soap:Body></soap:Envelope>".utf8)
        await #expect(throws: LoginError.rejected(message: "No such account")) {
            try await LoginClient(http: FakeHTTP { _ in (500, fault) }).login(server: server, username: "a", password: "b")
        }
    }

    @Test func aConnectionProblemIsNotARejection() async throws {
        await #expect(throws: LoginError.unreachable) {
            try await LoginClient(http: FakeHTTP { _ in throw URLError(.notConnectedToInternet) }).login(server: server, username: "a", password: "b")
        }
        await #expect(throws: LoginError.badReply) {
            try await LoginClient(http: FakeHTTP { _ in (503, Data("Down for maintenance".utf8)) }).login(server: server, username: "a", password: "b")
        }
    }

    /// Not even to the rest of lotro.com, whatever SSG's list of servers says.
    @Test(arguments: ["https://evil.com/login", "https://www.lotro.com/login", "https://forums.lotro.com/GLS.AuthServer/Service.asmx", "https://lotro.com/x",
                      "https://gls.lotro.com.evil.com/x", "https://gls.lotro.com:8443/x", "https://user@gls.lotro.com/x", "https://x.gls.lotro.com/x", "ftp://gls.lotro.com/x"])
    func neverSendsAPasswordElsewhere(server: String) async throws {
        let http = FakeHTTP { _ in (200, Data()) }
        await #expect(throws: ServerError.self) {
            try await LoginClient(http: http).login(server: URL(string: server)!, username: "a", password: "b")
        }
        #expect(http.requests.isEmpty)
    }

    @Test(arguments: ["http://gls.lotro.com/GLS.AuthServer/Service.asmx", "https://GLS-bullroarer.lotro.com/GLS.AuthServer/Service.asmx"])
    func sendsItOnlyToTheLoginServersOverHTTPS(server: String) async throws {
        let answer = reply([("LOTRO", "SUB1")]), http = FakeHTTP { _ in (200, answer) }
        _ = try await LoginClient(http: http).login(server: URL(string: server)!, username: "a", password: "b")
        #expect(http.requests.map { $0.url?.scheme } == ["https"])
    }

    @Test func aPasswordCannotBePrinted() {
        let password: Password = "SpeakFriend"
        var dumped = ""
        dump(password, to: &dumped)
        for text in [String(describing: password), String(reflecting: password), "\(password)", dumped] { #expect(!text.contains("SpeakFriend")) }
    }

    /// Inside the sealed box, as before it had a type of its own, so that older saved passwords still open.
    @Test func aPasswordIsSavedAsPlainText() throws {
        let saved = Data(#"{"username":"me","password":"pw"}"#.utf8)
        #expect(try JSONDecoder().decode(StoredCredentials.self, from: saved).credentials == Credentials(username: "me", password: "pw"))
        let again = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(StoredCredentials(Credentials(username: "me", password: "pw"))))
        #expect(again == ["username": "me", "password": "pw"])
    }

    /// Encoding any of these would give their secrets to whoever asked.
    @Test func nothingSecretCanBeEncoded() {
        let secrets: [Any] = [Password("pw"), Credentials(username: "me", password: "pw"), Session(ticket: "T", subscriptions: [])]
        for secret in secrets { #expect(!(secret is any Encodable) && !(secret is any Decodable), "\(type(of: secret))") }
    }

    @Test func aPrintedSessionShowsNoSecrets() {
        let session = Session(ticket: "TICKET", subscriptions: [Subscription(id: "SUB1", title: "MyName")])
        var dumped = ""
        dump(session, to: &dumped)
        dump(session.subscriptions, to: &dumped)
        for text in [String(describing: session), String(reflecting: session), dumped, "\(session.subscriptions)"] {
            #expect(!text.contains("TICKET") && !text.contains("SUB1") && !text.contains("MyName"))
        }
    }
}

@Suite struct LoginQueueTests {
    let session = Session(ticket: "T+1", subscriptions: [])
    let subscription = Subscription(id: "SUB1", title: "")

    func status(nowServing: Int) -> WorldStatus {
        WorldStatus(loginServers: ["l"], queueURLs: ["http://10.0.0.1:1/LoginQueue"], nowServing: nowServing)
    }

    func config() async throws -> LauncherConfig {
        let data = try fixture("config.xml")
        return try await ServerClient(http: FakeHTTP { _ in (200, data) }).config(at: URL(string: "https://gls.lotro.com/c")!)
    }

    static func number(_ number: String, serving: String, result: String = "0x00000000") -> Data {
        Data("<Result><Command>TakeANumber</Command><HResult>\(result)</HResult><QueueName>Q</QueueName><QueueNumber>\(number)</QueueNumber><NowServingNumber>\(serving)</NowServingNumber><LoginTier>0</LoginTier><ContextNumber>0x00003b50</ContextNumber></Result>".utf8)
    }

    @Test func goesStraightInWhenAlreadyServed() async throws {
        let http = FakeHTTP { _ in (200, Self.number("0x00000010", serving: "0x00000010")) }
        let queue = LoginQueue(http: http, config: try await config()) { _ in Issue.record("should not wait") }
        try await queue.wait(status: status(nowServing: 16), session: session, subscription: subscription) { _ in Issue.record("no position") }
        let request = try #require(http.requests.first)
        #expect(request.url?.absoluteString == "https://gls.lotro.com/GLS.AuthServer/LoginQueue.aspx")
        #expect(body(request) == "command=TakeANumber&subscription=SUB1&ticket=T%2B1&ticket_type=GLS&queue_url=http%3A%2F%2F10.0.0.1%3A1%2FLoginQueue")
    }

    /// SSG's launcher picks one at random too. A busy world has several.
    @Test func theWaitIsSpreadOverTheWorldsQueuesButStaysInOne() async throws {
        let queues = (1...4).map { "Q\($0)" }, status = WorldStatus(loginServers: ["l"], queueURLs: queues, nowServing: 0)
        var chosen: Set<String> = []
        for _ in 0..<60 {
            let (queue, http) = try await queue([Self.number("0x3", serving: "0x1"), Self.number("0x3", serving: "0x2"), Self.number("0x3", serving: "0x3")])
            try await queue.wait(status: status, session: session, subscription: subscription) { _ in }
            let used = Set(http.requests.map { String(body($0).suffix(2)) })
            #expect(http.requests.count == 3 && used.count == 1)
            chosen.formUnion(used)
        }
        #expect(chosen == Set(queues))
    }

    /// Replies in order; the last one repeats.
    func queue(_ replies: [Data?], pauses: Counter = Counter(from: 0), interval: String? = nil) async throws -> (LoginQueue, FakeHTTP) {
        let next = Counter(from: 0)
        let http = FakeHTTP { _ in
            guard let reply = replies[min(next.next(), replies.count - 1)] else { throw URLError(.networkConnectionLost) }
            return (200, reply)
        }
        let live = try await config()
        var values = Dictionary(uniqueKeysWithValues: ["URL", "RefreshSeconds"].map { ("WorldQueue.LoginQueue.\($0)", live["WorldQueue.LoginQueue.\($0)"]) }).compactMapValues(\.self)
        for key in ["TakeANumber", "LeaveQueue"] { values["WorldQueue.\(key).Parameters"] = live["WorldQueue.\(key).Parameters"] }
        if let interval { values["WorldQueue.LoginQueue.RefreshSeconds"] = interval }
        return (LoginQueue(http: http, config: LauncherConfig(values)) { pauses.record(Int($0.components.seconds)) }, http)
    }

    @Test func asksAgainUntilServed() async throws {
        let positions = Counter(from: 0), pauses = Counter(from: 0)
        let (queue, http) = try await queue([Self.number("0x14", serving: "0x10"), Self.number("0x14", serving: "0x12"), Self.number("0x14", serving: "0x15")], pauses: pauses)
        try await queue.wait(status: status(nowServing: 16), session: session, subscription: subscription) { positions.record($0) }
        #expect(positions.recorded == [4, 2])
        #expect(pauses.recorded == [20, 20])
        #expect(http.requests.map(body).allSatisfy { $0 == body(http.requests[0]) } && http.requests.count == 3)
    }

    @Test(arguments: [("10", 10), ("1", 5), ("900", 120), ("x", 20)]) func waitsAsLongAsSSGAsksWithinReason(setting: String, seconds: Int) async throws {
        let pauses = Counter(from: 0)
        let (queue, _) = try await queue([Self.number("0x2", serving: "0x1"), Self.number("0x2", serving: "0x2")], pauses: pauses, interval: setting)
        try await queue.wait(status: status(nowServing: 0), session: session, subscription: subscription) { _ in }
        #expect(pauses.recorded == [seconds])
    }

    @Test func aBriefFaultDoesNotLoseThePlace() async throws {
        let refused = Self.number("0x0", serving: "0x0", result: "0x80004005")
        let (queue, http) = try await queue([Self.number("0x2", serving: "0x1"), nil, refused, Self.number("0x2", serving: "0x2")])
        try await queue.wait(status: status(nowServing: 0), session: session, subscription: subscription) { _ in }
        #expect(http.requests.count == 4)
    }

    @Test func aLastingFaultEndsTheWait() async throws {
        let (queue, _) = try await queue([Self.number("0x2", serving: "0x1"), nil])
        await #expect(throws: (any Error).self) { try await queue.wait(status: status(nowServing: 0), session: session, subscription: subscription) { _ in } }
    }

    @Test func onlyANegativeResultIsAFailure() async throws {
        let (queue, _) = try await queue([Self.number("0x2", serving: "0x2", result: "0x00000001")])
        try await queue.wait(status: status(nowServing: 0), session: session, subscription: subscription) { _ in }
    }

    @Test func aWorldWithoutAQueueNeedsNoNumber() async throws {
        let http = FakeHTTP { _ in (200, Data()) }
        let queue = LoginQueue(http: http, config: try await config()) { _ in }
        try await queue.wait(status: WorldStatus(loginServers: ["l"], queueURLs: [], nowServing: 0), session: session, subscription: subscription) { _ in }
        #expect(http.requests.isEmpty)
    }

    /// The queue gets the ticket, which is as good as a password.
    @Test(arguments: ["https://forums.lotro.com/LoginQueue.aspx", "https://evil.com/LoginQueue.aspx"])
    func theTicketGoesOnlyToALoginServer(address: String) async throws {
        let http = FakeHTTP { _ in (200, Self.number("0x1", serving: "0x1")) }
        let live = try await config()
        let config = LauncherConfig(["WorldQueue.LoginQueue.URL": address, "WorldQueue.TakeANumber.Parameters": try #require(live["WorldQueue.TakeANumber.Parameters"])])
        let queue = LoginQueue(http: http, config: config) { _ in }
        await #expect(throws: ServerError.self) { try await queue.wait(status: status(nowServing: 0), session: session, subscription: subscription) { _ in } }
        #expect(http.requests.isEmpty)
    }

    @Test func withoutTheQueuesSettingsNothingIsSent() async throws {
        let http = FakeHTTP { _ in (200, Self.number("0x1", serving: "0x1")) }
        let queue = LoginQueue(http: http, config: LauncherConfig([:])) { _ in }
        await #expect(throws: ServerError.self) { try await queue.wait(status: status(nowServing: 0), session: session, subscription: subscription) { _ in } }
        #expect(http.requests.isEmpty)
    }

    @Test func aRefusedNumberIsAnError() async throws {
        let queue = LoginQueue(http: FakeHTTP { _ in (200, Self.number("0x0", serving: "0x0", result: "0x80004005")) }, config: try await config()) { _ in }
        await #expect(throws: (any Error).self) {
            try await queue.wait(status: status(nowServing: 1), session: session, subscription: subscription) { _ in }
        }
    }

    @Test func cancellingLeavesTheQueue() async throws {
        let http = FakeHTTP { _ in (200, Self.number("0x00000014", serving: "0x00000010")) }
        let queue = LoginQueue(http: http, config: try await config()) { _ in try await Task.sleep(for: .seconds(60)) }
        let waiting = Counter(from: 0)
        let task = Task { try await queue.wait(status: status(nowServing: 16), session: session, subscription: subscription) { waiting.record($0) } }
        while waiting.recorded.isEmpty { await Task.yield() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(http.requests.count == 2)
        #expect(body(http.requests[1]) == "command=LeaveQueue&subscription=SUB1&context=0x00003b50&ticket_type=GLS&queue_url=http%3A%2F%2F10.0.0.1%3A1%2FLoginQueue")
    }
}
