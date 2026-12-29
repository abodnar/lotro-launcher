import Foundation
import Testing
@testable import LotroKit

/// Reads the code itself, so that a change which could send a password or login ticket somewhere new can't go by unnoticed.
/// The app can't read either one: `Password` and `Session.ticket` are internal to LotroKit. These rules cover LotroKit itself.
/// If one of these fails, the change needs a careful look, not just a new line in the list.
@Suite struct SecretsStayHomeTests {
    static let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardizedFileURL

    /// Every Swift file in `Sources`, by its path from there, with its comments taken out.
    static let files: [String: String] = {
        let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        var files: [String: String] = [:]
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            let code = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : String(line)
            }.joined(separator: "\n")
            files[String(file.standardizedFileURL.path.dropFirst(sources.path.count + 1))] = code
        }
        return files
    }()

    /// The files where this appears in code.
    func files(using pattern: some RegexComponent) -> [String] {
        Self.files.filter { $0.value.contains(pattern) }.keys.sorted()
    }

    @Test func theCodeWasFound() {
        #expect(Self.files.count > 20 && Self.files["LotroKit/LoginClient.swift"] != nil)
    }

    @Test func aPasswordIsReadOnlyToSendItToSSG() {
        #expect(files(using: /\.revealed\b/) == ["LotroKit/LoginClient.swift"])
        // The only other way to its text, and it goes straight into the sealed box.
        #expect(files(using: /StoredCredentials/) == ["LotroKit/CredentialStore.swift", "LotroKit/LoginClient.swift"])
        #expect(files(using: /\bPassword\s*:\s*[^\n{]*\b(Codable|Encodable|Decodable)\b|extension\s+(Password|Credentials|Session)\b[^\n{]*\b(Codable|Encodable|Decodable)\b/) == [])
    }

    @Test func aTicketIsReadOnlyToSendItToSSGOrTheGame() {
        #expect(files(using: /\.ticket\b/) == ["LotroKit/GameRunner.swift", "LotroKit/LoginClient.swift", "LotroKit/LoginQueue.swift"])
    }

    /// Everything goes through `URLSessionHTTP`, `URLSessionDownloader` or the test server's certificate check.
    @Test func connectionsAreMadeInOnlyThreePlaces() {
        #expect(files(using: /URLSession\s*\(/) == ["LotroKit/Downloader.swift", "LotroKit/ServerClient.swift", "LotroKit/TestServerCertificate.swift"])
    }

    @Test func noOtherWayToReachTheNetwork() {
        let other = /URLSession\.shared|URLSession\s*=\s*\.shared|import\s+Network|NWConnection|NSURLConnection|CFStream|CFSocket|CFHTTPMessage|\bsocket\s*\(|\bconnect\s*\(|dlopen|NSClassFromString|@testable|unsafeBitCast|unsafeDowncast|withUnsafeBytes\s*\(\s*of|withUnsafe(Mutable)?Pointer\s*\(\s*to|Mirror\s*\(\s*reflecting/
        #expect(files(using: other) == [])
    }

    /// Requests that carry something are only sent to SSG's login servers.
    @Test func onlyTheLoginAndTheQueuePost() {
        #expect(files(using: /httpMethod\s*=\s*"POST"/) == ["LotroKit/LoginQueue.swift", "LotroKit/ServerClient.swift"])
        #expect(files(using: /soapRequest\(/).allSatisfy { ["LotroKit/LoginClient.swift", "LotroKit/ServerClient.swift"].contains($0) })
        #expect(files(using: /loginServer\(/) == ["LotroKit/GameRunner.swift", "LotroKit/LoginClient.swift", "LotroKit/LoginQueue.swift"])
    }

    @Test func theLoginServersAreOnlySSGs() {
        #expect(loginHosts == ["gls.lotro.com", "gls-bullroarer.lotro.com"])
    }
}
