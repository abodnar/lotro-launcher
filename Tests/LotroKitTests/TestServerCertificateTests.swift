import Foundation
import Security
import Testing
@testable import LotroKit

/// Self-made certificates, and servers on this Mac that use them.
final class CertificateMaker: Sendable {
    struct Failure: Error { let output: String }
    static let day: TimeInterval = 86400

    let folder: TemporaryFolder

    init() throws {
        folder = try TemporaryFolder()
        try folder.write("""
            [ca]
            default_ca = own
            [own]
            database = index
            serial = serial
            new_certs_dir = .
            default_md = sha256
            policy = any
            unique_subject = no
            [any]
            commonName = supplied
            """, to: "settings")
        try folder.write("", to: "index")
        try folder.write("01", to: "serial")
        for name in ["root", "other-root"] {
            try key(name)
            try sign(name, by: name, days: -900...900, extensions: "basicConstraints = critical, CA:true\nkeyUsage = critical, keyCertSign")
        }
    }

    @discardableResult private func run(_ arguments: [String]) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = folder.url
        (process.standardOutput, process.standardError) = (pipe, pipe)
        try process.run()
        let output = String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(output: output) }
        return output
    }

    func key(_ name: String) throws { try run(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "\(name).key"]) }

    private func sign(_ name: String, by issuer: String, key: String? = nil, days: ClosedRange<Double>, extensions: String) throws {
        let format = DateFormatter()
        (format.locale, format.timeZone, format.dateFormat) = (Locale(identifier: "en_US_POSIX"), .gmt, "yyMMddHHmmss'Z'")
        func date(_ day: Double) -> String { format.string(from: .now + day * Self.day) }
        try folder.write(extensions, to: "\(name).extensions")
        try folder.write("[req]\ndistinguished_name = subject\nprompt = no\n[subject]\nCN = \(name)", to: "\(name).subject")
        try run(["req", "-new", "-config", "\(name).subject", "-key", "\(key ?? name).key", "-out", "\(name).request"])
        try run(["ca", "-batch", "-config", "settings", "-in", "\(name).request", "-out", "\(name).pem", "-startdate", date(days.lowerBound), "-enddate", date(days.upperBound), "-extfile", "\(name).extensions", "-notext"]
            + (name == issuer ? ["-selfsign", "-keyfile", "\(name).key"] : ["-cert", "\(issuer).pem", "-keyfile", "\(issuer).key"]))
    }

    /// A certificate for a server, signed by an authority between it and the root. `days` are counted from today.
    func server(_ name: String, for host: String, key: String, days: ClosedRange<Double>, root: String = "root", authorityDays: ClosedRange<Double> = -800...800) throws {
        let authority = "\(name)-authority"
        try self.key(authority)
        try sign(authority, by: root, days: authorityDays, extensions: "basicConstraints = critical, CA:true\nkeyUsage = critical, keyCertSign")
        if !FileManager.default.fileExists(atPath: folder.url.appending(path: "\(key).key").path) { try self.key(key) }
        try sign(name, by: authority, key: key, days: days, extensions: "basicConstraints = critical, CA:false\nkeyUsage = critical, digitalSignature\nextendedKeyUsage = serverAuth\nsubjectAltName = DNS:\(host)")
    }

    func certificate(_ name: String) throws -> SecCertificate {
        let text = try String(contentsOf: folder.url.appending(path: "\(name).pem"), encoding: .utf8)
        let lines = text.split(separator: "\n").drop { !$0.hasPrefix("-----BEGIN") }.dropFirst().prefix { !$0.hasPrefix("-----") }
        let content = try #require(Data(base64Encoded: lines.joined()))
        return try #require(SecCertificateCreateWithData(nil, content as CFData))
    }

    /// As a connection to this host would hand it over.
    func trust(_ name: String, host: String) throws -> SecTrust {
        var trust: SecTrust?
        SecTrustCreateWithCertificates(try [certificate(name), certificate("\(name)-authority")] as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust)
        return try #require(trust)
    }

    /// Answers every request with a short page, over TLS. It ends when the result is released.
    func serve(_ name: String, key: String) async throws -> Server { try await Server(name, key: key, in: folder) }

    final class Server: Sendable {
        let address: URL
        private let process: Process, folder: TemporaryFolder

        init(_ name: String, key: String, in folder: TemporaryFolder) async throws {
            self.folder = folder
            // Another test can take the free port before openssl does. Then openssl ends, and another port is tried.
            for _ in 0..<10 {
                let port = try freePort(), process = Process()
                process.executableURL = URL(filePath: "/usr/bin/openssl")
                process.arguments = ["s_server", "-accept", "\(port)", "-cert", "\(name).pem", "-key", "\(key).key", "-CAfile", "\(name)-authority.pem", "-www", "-quiet"]
                process.currentDirectoryURL = folder.url
                (process.standardOutput, process.standardError, process.standardInput) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
                try process.run()
                if try await eventually({ isListening(port) || !process.isRunning }), process.isRunning {
                    (self.process, address) = (process, URL(string: "https://localhost:\(port)/")!)
                    return
                }
                process.terminate()
            }
            throw ServerError(reason: "openssl didn't start listening.")
        }

        deinit { process.terminate() }
    }
}

private func address(_ port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    (address.sin_family, address.sin_port, address.sin_addr.s_addr) = (sa_family_t(AF_INET), port.bigEndian, UInt32(INADDR_LOOPBACK).bigEndian)
    return address
}

private func using<Output>(_ address: inout sockaddr_in, _ work: (UnsafeMutablePointer<sockaddr>) -> Output) -> Output {
    withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, work) }
}

/// One that nothing listens on.
func freePort() throws -> UInt16 {
    let socket = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(socket) }
    var place = address(0), size = socklen_t(MemoryLayout<sockaddr_in>.size)
    try #require(using(&place) { bind(socket, $0, size) } == 0 && using(&place) { getsockname(socket, $0, &size) } == 0)
    return UInt16(bigEndian: place.sin_port)
}

private func isListening(_ port: UInt16) -> Bool {
    let socket = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(socket) }
    var place = address(port)
    return using(&place) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } == 0
}

@Suite struct TestServerCertificateTests {
    static let host = TestServerCertificate.host
    let maker: CertificateMaker

    init() throws { maker = try CertificateMaker() }

    /// The answer for a certificate that expired 30 days ago, except for what a test changes.
    func isAccepted(name: String = host, asked: String = host, days: ClosedRange<Double> = -400 ... -30, root: String = "root", authorityDays: ClosedRange<Double> = -800...800,
                    liveKey: @escaping @Sendable (CertificateMaker) throws -> PublicKey? = { try PublicKey($0.certificate("bullroarer")) }) async throws -> Bool {
        try maker.server("bullroarer", for: name, key: "shared", days: days, root: root, authorityDays: authorityDays)
        let maker = maker, rule = TestServerCertificate(host: Self.host, roots: [try maker.certificate("root")]) {
            guard let key = try liveKey(maker) else { throw URLError(.cannotConnectToHost) }
            return key
        }
        return await rule.accepted(try maker.trust("bullroarer", host: asked)) != nil
    }

    @Test func anExpiredCertificateWithTheLiveServersKeyIsAccepted() async throws { #expect(try await isAccepted()) }

    /// The live server's certificate is another one, so only the key can be compared.
    @Test func theKeyCountsAndNotTheCertificate() async throws {
        try maker.server("live", for: "gls.lotro.com", key: "shared", days: -10...300)
        #expect(try await isAccepted { try PublicKey($0.certificate("live")) })
    }

    @Test func anotherKeyIsRefused() async throws {
        try maker.server("live", for: "gls.lotro.com", key: "new", days: -10...300)
        #expect(try await !isAccepted { try PublicKey($0.certificate("live")) })
    }

    @Test func withoutTheLiveServersKeyItIsRefused() async throws { #expect(try await !isAccepted { _ in nil }) }

    @Test(arguments: ["gls.lotro.com", "lotro.com", "gls-bullroarer.lotro.com.example.com", "*.example.com"]) func aCertificateForAnotherServerIsRefused(name: String) async throws {
        #expect(try await !isAccepted(name: name))
    }

    /// As SSG's is.
    @Test func aCertificateForAllOfTheDomainIsAccepted() async throws { #expect(try await isAccepted(name: "*.lotro.com")) }

    @Test func anUnknownRootIsRefused() async throws { #expect(try await !isAccepted(root: "other-root")) }

    @Test func oneThatIsNotValidYetIsRefused() async throws { #expect(try await !isAccepted(days: 5...300)) }

    /// The usual check takes care of that one, so there's nothing to except.
    @Test func oneThatHasNotExpiredIsNoException() async throws { #expect(try await !isAccepted(days: -10...300)) }

    @Test(arguments: [-800.0 ... -20, 5...800]) func anAuthorityThatIsNotValidTodayIsRefused(days: ClosedRange<Double>) async throws {
        #expect(try await !isAccepted(authorityDays: days))
    }

    @Test func aSelfSignedCertificateIsRefused() async throws {
        let root = try maker.certificate("other-root"), key = try #require(PublicKey(root))
        var trust: SecTrust?
        SecTrustCreateWithCertificates(root, SecPolicyCreateSSL(true, Self.host as CFString), &trust)
        #expect(await TestServerCertificate(host: Self.host, roots: [root]) { key }.accepted(try #require(trust)) == nil)
    }

    @Test func onlyTheTestServerIsCovered() {
        let rule = TestServerCertificate()
        for host in [Self.host, "GLS-bullroarer.lotro.com"] { #expect(rule.covers(host)) }
        for host in ["gls.lotro.com", "lotro.com", "gls-bullroarer.lotro.com.", "x.gls-bullroarer.lotro.com", "gls-bullroarer.lotro.com.example.com", "gls-bullroarer-lotro.com", ""] { #expect(!rule.covers(host), "\(host)") }
    }

    // MARK: Over real connections, to servers on this Mac

    /// Asks a server with an expired certificate, with the live server's key read from another one.
    func ask(_ server: CertificateMaker.Server, live: URL, host: String = "localhost", trustsLive: Bool = true) async throws -> Int {
        let root = try maker.certificate("root"), other = try maker.certificate("other-root")
        let rule = TestServerCertificate(host: host, roots: [root]) { try await PublicKey.proven(by: live, roots: [trustsLive ? root : other]) }
        return try await URLSessionHTTP(exception: rule).send(URLRequest(url: server.address)).1.statusCode
    }

    @Test func aConnectionIsMadeOnlyWithTheLiveServersKey() async throws {
        try maker.server("bullroarer", for: "localhost", key: "shared", days: -400 ... -30)
        try maker.server("live", for: "localhost", key: "shared", days: -10...300)
        try maker.server("changed", for: "localhost", key: "new", days: -10...300)
        try maker.server("expired", for: "localhost", key: "shared", days: -400 ... -5)
        try maker.server("elsewhere", for: "example.com", key: "shared", days: -10...300)
        let server = try await maker.serve("bullroarer", key: "shared"), live = try await maker.serve("live", key: "shared")
        #expect(try await ask(server, live: live.address) == 200)

        await #expect(throws: URLError.self, "Another server") { try await ask(server, live: live.address, host: "127.0.0.1") }
        await #expect(throws: URLError.self, "The usual rules") { try await URLSessionHTTP().send(URLRequest(url: server.address)) }
        for name in ["changed", "expired", "elsewhere"] {
            let live = try await maker.serve(name, key: name == "changed" ? "new" : "shared")
            await #expect(throws: URLError.self, "\(name)") { try await ask(server, live: live.address) }
        }
        await #expect(throws: URLError.self, "A live server from an unknown authority") { try await ask(server, live: live.address, trustsLive: false) }
        let nobody = URL(string: "https://localhost:\(try freePort())/")!
        await #expect(throws: URLError.self, "No live server") { try await ask(server, live: nobody) }
    }

    /// Without roots of its own, a test's live server is one that macOS doesn't trust.
    @Test func theLiveServerIsCheckedByMacOS() async throws {
        try maker.server("live", for: "localhost", key: "shared", days: -10...300)
        let live = try await maker.serve("live", key: "shared")
        await #expect(throws: URLError.self) { try await PublicKey.proven(by: live.address) }
        #expect(try await PublicKey.proven(by: live.address, roots: [maker.certificate("root")]) == PublicKey(maker.certificate("live")))
    }
}
