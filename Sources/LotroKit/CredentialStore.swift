import CryptoKit
import Foundation
import LocalAuthentication
import Security

public struct Credentials: Sendable, Equatable, Codable {
    public let username: String
    public let password: String
    public init(username: String, password: String) { self.username = username; self.password = password }
}
extension Credentials: Redacted {}

public enum CredentialError: Error, Equatable {
    /// The person declined or failed the prompt. The saved password is still good.
    case cancelled
    /// The saved password can't be read and has to be entered again.
    case unusable

    init(_ error: any Error) {
        let error = error as NSError
        self = error.domain == LAError.errorDomain && error.code != LAError.passcodeNotSet.rawValue ? .cancelled : .unusable
    }
}

public protocol CredentialStore: Sendable {
    func savedUsername() -> String?
    func save(_ credentials: Credentials) throws
    func unlock(reason: String) async throws -> Credentials
    func delete() throws
}

/// Encrypts to a P-256 key: an ephemeral key agreement, HKDF-SHA256, then AES-GCM.
enum SealedCredentials {
    private static let publicKeyLength = 64

    static func seal(_ credentials: Credentials, for recipient: P256.KeyAgreement.PublicKey) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey(), sender = ephemeral.publicKey.rawRepresentation
        let key = symmetricKey(try ephemeral.sharedSecretFromKeyAgreement(with: recipient), sender)
        guard let box = try AES.GCM.seal(JSONEncoder().encode(credentials), using: key, authenticating: sender).combined else { throw CredentialError.unusable }
        // CryptoKit's data may not start at index 0, so copy it into data that does.
        var sealed = Data()
        sealed.append(sender)
        sealed.append(box)
        return sealed
    }

    static func open(_ data: Data, agree: (P256.KeyAgreement.PublicKey) throws -> SharedSecret) throws -> Credentials {
        guard data.count > publicKeyLength else { throw CredentialError.unusable }
        let sender = Data(data.prefix(publicKeyLength))
        let secret = try agree(try P256.KeyAgreement.PublicKey(rawRepresentation: sender))
        let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst(publicKeyLength)))
        return try JSONDecoder().decode(Credentials.self, from: AES.GCM.open(box, using: symmetricKey(secret, sender), authenticating: sender))
    }

    private static func symmetricKey(_ secret: SharedSecret, _ sender: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: sender, sharedInfo: Data("LOTRO Launcher password".utf8), outputByteCount: 32)
    }
}

/// Saves the password so that only this Mac's Secure Enclave can unlock it, and only with Touch ID or the Mac's password.
public struct EnclaveCredentialStore: CredentialStore {
    private let folder: URL
    private var keyFile: URL { folder.appending(path: "key") }
    private var sealedFile: URL { folder.appending(path: "password") }
    private var usernameFile: URL { folder.appending(path: "username") }

    public init(folder: URL) { self.folder = folder }

    public func savedUsername() -> String? {
        guard FileManager.default.fileExists(atPath: keyFile.path), FileManager.default.fileExists(atPath: sealedFile.path) else { return nil }
        return try? String(contentsOf: usernameFile, encoding: .utf8)
    }

    public func save(_ credentials: Credentials) throws {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error) else {
            throw error?.takeRetainedValue() ?? CredentialError.unusable
        }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let sealed = try SealedCredentials.seal(credentials, for: key.publicKey)
        try delete()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write(key.dataRepresentation, to: keyFile)
        try write(sealed, to: sealedFile)
        try write(Data(credentials.username.utf8), to: usernameFile)
    }

    public func unlock(reason: String) async throws -> Credentials {
        // The prompt blocks its thread, so keep it off the caller's.
        try await Task.detached {
            do {
                let context = LAContext()
                context.localizedReason = reason
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: Data(contentsOf: keyFile), authenticationContext: context)
                return try SealedCredentials.open(Data(contentsOf: sealedFile)) { try key.sharedSecretFromKeyAgreement(with: $0) }
            } catch {
                throw CredentialError(error)
            }
        }.value
    }

    public func delete() throws {
        for file in [keyFile, sealedFile, usernameFile] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Created private from the start, rather than restricted afterwards.
    private func write(_ data: Data, to file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
    }
}
