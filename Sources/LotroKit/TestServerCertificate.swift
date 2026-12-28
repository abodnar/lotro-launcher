import Foundation
import Security
import Synchronization

/// The certificate of SSG's test server expired on 30 April 2026, and SSG hasn't replaced it.
/// This accepts it only if all of these hold. Why that's safe is in `docs/how-lotro-works.md`.
///
/// 1. The connection is to that server.
/// 2. Nothing is wrong with the certificate except that it has expired: its name and its chain to a root that macOS trusts are right.
/// 3. Its key is the one that the live server proves to have at that moment, over a connection that macOS has fully checked.
///
/// There's nothing weaker to fall back to. A certificate that isn't accepted here is refused.
struct TestServerCertificate: Sendable {
    static let host = "gls-bullroarer.lotro.com"
    static let liveServer = URL(string: "https://gls.lotro.com/")!

    private let host: String
    private let liveKey: @Sendable () async throws -> PublicKey
    /// Only tests have roots of their own. `nil` stands for those that macOS trusts.
    private let roots: [SecCertificate]?

    init() { self.init(host: Self.host, roots: nil) { try await PublicKey.proven(by: Self.liveServer) } }

    init(host: String, roots: [SecCertificate]?, liveKey: @escaping @Sendable () async throws -> PublicKey) {
        (self.host, self.roots, self.liveKey) = (host, roots, liveKey)
    }

    /// Whether this rule is about the server at all. Any other is left to macOS.
    func covers(_ host: String) -> Bool { host.lowercased() == self.host }

    /// Returns what to accept the connection with, or `nil` to refuse it.
    func accepted(_ trust: SecTrust, now: Date = .now) async -> SecTrust? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              let checked = withoutExpiry(chain, now), let key = PublicKey(leaf) else { return nil }
        guard let live = try? await liveKey(), live == key else { return nil }
        return checked
    }

    /// The same certificates, looked at just before the first one expired. `nil` if anything else is wrong with them.
    private func withoutExpiry(_ chain: [SecCertificate], _ now: Date) -> SecTrust? {
        guard let start = SecCertificateCopyNotValidBeforeDate(chain[0]) as Date?, let end = SecCertificateCopyNotValidAfterDate(chain[0]) as Date?, start < end, end < now else { return nil }
        // What macOS says about it today has to be the expiry, too.
        guard case .failure(errSecCertificateExpired) = evaluated(chain, at: now), case .success(let checked) = evaluated(chain, at: max(start, end - 3600)), let used = SecTrustCopyCertificateChain(checked) as? [SecCertificate], used.count > 1 else { return nil }
        // The others still have to be valid today.
        let othersAreValid = used.dropFirst().allSatisfy {
            guard let start = SecCertificateCopyNotValidBeforeDate($0) as Date?, let end = SecCertificateCopyNotValidAfterDate($0) as Date? else { return false }
            return (start...end).contains(now)
        }
        return othersAreValid ? checked : nil
    }

    private enum Verdict { case success(SecTrust), failure(OSStatus) }

    private func evaluated(_ chain: [SecCertificate], at date: Date) -> Verdict {
        var made: SecTrust?, problem: CFError?
        let status = SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, host as CFString), &made)
        guard status == errSecSuccess, let trust = made else { return .failure(status) }
        for status in [SecTrustSetVerifyDate(trust, date as CFDate), roots.map { SecTrustSetAnchorCertificates(trust, $0 as CFArray) } ?? errSecSuccess] where status != errSecSuccess { return .failure(status) }
        return SecTrustEvaluateWithError(trust, &problem) ? .success(trust) : .failure(problem.map { OSStatus(CFErrorGetCode($0)) } ?? errSecInternalError)
    }
}

/// A server's public key, to compare with another's.
struct PublicKey: Equatable, Sendable {
    let kind: String, content: Data

    init?(_ certificate: SecCertificate) {
        guard let key = SecCertificateCopyKey(certificate), let kind = (SecKeyCopyAttributes(key) as? [CFString: Any])?[kSecAttrKeyType] as? String,
              let content = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        (self.kind, self.content) = (kind, content)
    }

    /// Asks each time, so a key that SSG has replaced doesn't count. Throws unless the whole request worked, because only then has the server proven that it has the key.
    static func proven(by server: URL, roots: [SecCertificate]? = nil) async throws -> PublicKey {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        let reader = Reader(server, roots), session = URLSession(configuration: configuration, delegate: reader, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        // Any answer will do.
        _ = try await session.data(from: server)
        guard let key = reader.key.withLock({ $0 }) else { throw URLError(.serverCertificateUntrusted) }
        return key
    }

    /// Looks at the certificate of a connection, and leaves the decision about it to macOS.
    private final class Reader: NSObject, URLSessionTaskDelegate, Sendable {
        let key = Mutex<PublicKey?>(nil)
        private let host: String?, roots: [SecCertificate]?
        init(_ server: URL, _ roots: [SecCertificate]?) { (host, self.roots) = (server.host(), roots) }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard challenge.protectionSpace.host == host, let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
            if let roots { SecTrustSetAnchorCertificates(trust, roots as CFArray) }
            guard SecTrustEvaluateWithError(trust, nil), let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return (.cancelAuthenticationChallenge, nil) }
            key.withLock { $0 = PublicKey(leaf) }
            return roots == nil ? (.performDefaultHandling, nil) : (.useCredential, URLCredential(trust: trust))
        }

        /// Another server's word doesn't count.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
