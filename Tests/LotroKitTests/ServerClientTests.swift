import Foundation
import Testing
@testable import LotroKit

@Suite struct ServerClientTests {
    func client(_ data: Data, status: Int = 200) -> (ServerClient, FakeHTTP) {
        let http = FakeHTTP { _ in (status, data) }
        return (ServerClient(http: http), http)
    }

    let peregrin = World(id: "Peregrin [RP]", statusURL: URL(string: "http://gls.lotro.com/status?s=1")!, chatServer: "c")

    @Test func readsTheWorldsInOrder() async throws {
        let (client, http) = client(try fixture("datacenters.xml"))
        let center = try await client.datacenter()
        #expect(center.worlds.map(\.id) == ["Grond [EU]", "Sting", "Peregrin [RP]", "Meriadoc [EU-RP]", "Glamdring", "Orcrist [EU]", "Angmar", "Mordor[EU]"])
        #expect(center.worlds[2].chatServer == "64.37.178.11:2900")
        #expect(center.patchServer == "patch.lotro.com:6015")
        #expect(center.authServer.absoluteString == "https://gls.lotro.com/GLS.AuthServer/Service.asmx")
        #expect(http.requests.first?.url?.scheme == "https")
        #expect(http.requests.first?.value(forHTTPHeaderField: "SOAPAction") == "\"http://www.turbine.com/SE/GLS/GetDatacenters\"")
    }

    /// Its own addresses, and only over HTTPS.
    @Test func readsTheTestServersList() async throws {
        let data = try fixture("bullroarer/datacenters.xml"), http = FakeHTTP { _ in (200, data) }, client = ServerClient(testServer: http)
        let center = try await client.datacenter()
        #expect(http.requests.first?.url?.absoluteString == "https://gls-bullroarer.lotro.com/GLS.DataCenterServer/Service.asmx")
        #expect(center.worlds.map(\.id) == ["Bullroarer"] && center.worlds[0].chatServer == "64.37.178.50:2900" && center.patchServer == "64.37.178.42:8015")
        #expect(center.authServer.absoluteString.lowercased() == "https://gls-bullroarer.lotro.com/gls.authserver/service.asmx")
        #expect(center.configURL.absoluteString.lowercased() == "https://gls-bullroarer.lotro.com/launcher/br_lotro/lotrolauncher.server.config.xml")
        _ = try? await client.status(of: center.worlds[0])
        #expect(http.requests.last?.url?.absoluteString.lowercased().hasPrefix("https://gls-bullroarer.lotro.com/gls.datacenterserver/statusserver.aspx") == true)
    }

    @Test func sortsWorldsByTheFeedsOrder() async throws {
        let xml = "<R><Datacenter><Name>LOTRO</Name><Worlds><World><Name>B</Name><ChatServerUrl>b</ChatServerUrl><StatusServerUrl>http://gls.lotro.com/b</StatusServerUrl><Order>1</Order></World><World><Name>A</Name><ChatServerUrl>a</ChatServerUrl><StatusServerUrl>http://gls.lotro.com/a</StatusServerUrl><Order>0</Order></World></Worlds><AuthServer>https://gls.lotro.com/a</AuthServer><PatchServer>p:1</PatchServer><LauncherConfigurationServer>http://gls.lotro.com/c</LauncherConfigurationServer></Datacenter></R>"
        let (client, _) = client(Data(xml.utf8))
        #expect(try await client.datacenter().worlds.map(\.id) == ["A", "B"])
    }

    @Test func readsAWorldsStatus() async throws {
        let (client, http) = client(try fixture("status.xml"))
        let status = try #require(try await client.status(of: peregrin))
        #expect(status.loginServers.first == "64.37.178.11:9004")
        #expect(status.queueURLs == ["http://10.193.144.30:7082/LoginQueue", "http://10.193.144.30:7081/LoginQueue"])
        #expect(status.nowServing == 41446)
        #expect(http.requests.first?.url?.absoluteString == "https://gls.lotro.com/status?s=1")
    }

    @Test func anEmptyReplyMeansTheWorldIsUnavailable() async throws {
        let (client, _) = client(Data())
        #expect(try await client.status(of: peregrin) == nil)
    }

    /// Nobody can play on a world whose server answers without saying where to log in.
    @Test(arguments: [(503, ""), (404, "<html>"), (200, "<html><p>Maintenance</html>"), (200, "<Status/>")])
    func anyAnswerWithoutLoginServersMeansUnavailable(status: Int, body: String) async throws {
        let (client, _) = client(Data(body.utf8), status: status)
        #expect(try await client.status(of: peregrin) == nil)
    }

    @Test func noAnswerIsNotAStatus() async {
        let client = ServerClient(http: FakeHTTP { _ in throw URLError(.timedOut) })
        await #expect(throws: URLError.self) { try await client.status(of: peregrin) }
    }

    @Test func aListWithoutWorldsIsAProblem() async {
        let xml = "<R><Datacenter><Name>LOTRO</Name><AuthServer>https://gls.lotro.com/a</AuthServer><PatchServer>p:1</PatchServer><LauncherConfigurationServer>http://gls.lotro.com/c</LauncherConfigurationServer></Datacenter></R>"
        let (client, _) = client(Data(xml.utf8))
        await #expect(throws: ServerError.self) { try await client.datacenter() }
    }

    @Test func readsTheLauncherConfig() async throws {
        let (client, _) = client(try fixture("config.xml"))
        let config = try await client.config(at: URL(string: "http://gls.lotro.com/c.xml")!)
        #expect(config["GameClient.WIN64.Filename"] == "lotroclient64.exe")
        #expect(config["GameClient.WIN32.ArgTemplate"]?.hasPrefix("-a {SUBSCRIPTION} -h {LOGIN}") == true)
        #expect(config["No.Such.Key"] == nil)
    }

    @Test func theLastNonEmptyValueOfARepeatedKeyWins() async throws {
        let xml = #"<c><add key="A" value="1"/><add key="A" value="2"/><add key="A" value=""/></c>"#
        let (client, _) = client(Data(xml.utf8))
        #expect(try await client.config(at: URL(string: "https://gls.lotro.com/c")!)["A"] == "2")
    }

    @Test func aServerErrorIsNotAReply() async throws {
        let (client, _) = client(Data("<html>".utf8), status: 503)
        await #expect(throws: (any Error).self) { try await client.datacenter() }
    }

    @Test func upgradesToHTTPSAndRefusesOtherHosts() throws {
        #expect(try secured(URL(string: "http://gls.lotro.com/x")!).absoluteString == "https://gls.lotro.com/x")
        #expect(try secured(URL(string: "https://lotro.com/x")!).absoluteString == "https://lotro.com/x")
        for bad in ["https://lotro.com.evil.com", "https://evillotro.com", "ftp://gls.lotro.com/x", "https://lotro.com@evil.com/"] {
            #expect(throws: (any Error).self, "\(bad)") { try secured(URL(string: bad)!) }
        }
    }

    /// Bullroarer between its tests, and every world near the end of maintenance, run on but let in only staff.
    @Test(arguments: [("SSGEmployee", false), ("TurbineEmployee,TurbineVIP,EnterLockedWorld", false), ("TurbineEmployee, EnterLockedWorld", false),
                      ("TurbineEmployee,TurbineVIP,EnterLockedWorld,AngmarStd,MoriaSTD", true), ("TurbineEmployee,TurbineVIP,AngmarStd", true),
                      ("SSGEmployee,SomethingNew", true), ("", true), (" , ", true)])
    func aWorldForStaffOnlyIsClosed(roles: String, isOpen: Bool) async throws {
        let data = Data("<Status><loginservers>1:9004;</loginservers><allow_billing_role>\(roles)</allow_billing_role></Status>".utf8), http = FakeHTTP { _ in (200, data) }
        #expect((try await ServerClient(testServer: http).status(of: peregrin) != nil) == isOpen)
        #expect((try await ServerClient(http: http).status(of: peregrin) != nil) == isOpen)
    }

    @Test func matchesAWorldNameWithoutItsTag() async throws {
        let (client, _) = client(try fixture("datacenters.xml"))
        let worlds = try await client.datacenter().worlds
        #expect(matchWorld("Peregrin", in: worlds)?.id == "Peregrin [RP]")
        #expect(matchWorld("Mordor", in: worlds)?.id == "Mordor[EU]")
        #expect(matchWorld("Peregrin [RP]", in: worlds)?.id == "Peregrin [RP]")
        #expect(matchWorld("Landroval", in: worlds) == nil)
    }

    @Test func refusesRedirectsOnPostsOnly() async throws {
        let delegate = RedirectGuard()
        let response = HTTPURLResponse(url: URL(string: "https://gls.lotro.com")!, statusCode: 307, httpVersion: nil, headerFields: nil)!
        let next = URLRequest(url: URL(string: "https://elsewhere.com")!)
        // A place that a GET may go on to, so only the method can be why a POST doesn't.
        let moved = URLRequest(url: URL(string: "http://www.lotro.com/new")!)
        var post = URLRequest(url: URL(string: "https://gls.lotro.com")!)
        post.httpMethod = "POST"
        let session = URLSession(configuration: .ephemeral)
        #expect(await delegate.urlSession(session, task: session.dataTask(with: post), willPerformHTTPRedirection: response, newRequest: moved) == nil)
        let get = URLRequest(url: URL(string: "https://gls.lotro.com")!)
        #expect(await delegate.urlSession(session, task: session.dataTask(with: get), willPerformHTTPRedirection: response, newRequest: moved)?.url?.absoluteString == "https://www.lotro.com/new")
        #expect(await delegate.urlSession(session, task: session.dataTask(with: get), willPerformHTTPRedirection: response, newRequest: next) == nil)
    }
}
