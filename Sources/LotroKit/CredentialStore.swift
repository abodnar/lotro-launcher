import CryptoKit
import Foundation
import LocalAuthentication
import Security

public struct Credentials: Sendable, Equatable {
    public let username: String
    public let password: Password
    public init(username: String, password: Password) { self.username = username; self.password = password }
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

/// Someone whose password is saved.
public struct SavedAccount: Sendable, Equatable, Identifiable {
    /// Stays the same for as long as the account is saved, and says nothing about whose it is.
    public let id: String
    public let username: String
    public init(id: String, username: String) { self.id = id; self.username = username }

    /// Typing it with other capital letters doesn't make it another account.
    public func isNamed(_ name: String) -> Bool { username.caseInsensitiveCompare(name) == .orderedSame }
}
extension SavedAccount: Redacted {}

public protocol CredentialStore: Sendable {
    /// Everyone whose password is saved, by name.
    func accounts() -> [SavedAccount]
    /// Replaces what was saved for the same username.
    func save(_ credentials: Credentials) throws -> SavedAccount
    func unlock(_ account: SavedAccount, reason: String) async throws -> Credentials
    func delete(_ account: SavedAccount) throws
    func deleteAll() throws
}

/// Encrypts to a P-256 key: an ephemeral key agreement, HKDF-SHA256, then AES-GCM.
enum SealedCredentials {
    private static let publicKeyLength = 64

    static func seal(_ credentials: Credentials, for recipient: P256.KeyAgreement.PublicKey) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey(), sender = ephemeral.publicKey.rawRepresentation
        let key = symmetricKey(try ephemeral.sharedSecretFromKeyAgreement(with: recipient), sender)
        guard let box = try AES.GCM.seal(JSONEncoder().encode(StoredCredentials(credentials)), using: key, authenticating: sender).combined else { throw CredentialError.unusable }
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
        return try JSONDecoder().decode(StoredCredentials.self, from: AES.GCM.open(box, using: symmetricKey(secret, sender), authenticating: sender)).credentials
    }

    private static func symmetricKey(_ secret: SharedSecret, _ sender: Data) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: sender, sharedInfo: Data("LOTRO Launcher password".utf8), outputByteCount: 32)
    }
}

/// Saves passwords so that only this Mac's Secure Enclave can unlock them, and only with Touch ID or the Mac's password.
///
/// Every account has its own key, in its own folder in `Accounts`. Those whose names begin with a dot are unfinished or no longer wanted.
/// A folder goes in or out only by being renamed, so whatever interrupts this, each saved login is complete in one place.
public struct EnclaveCredentialStore: CredentialStore {
    private let folder: URL
    private let protection: SecAccessControlCreateFlags
    private var place: URL { folder.appending(path: "Accounts") }
    /// Where earlier versions kept the one account they knew.
    private var old: URL { folder.appending(path: "Account") }

    /// `folder` is where the app keeps its files.
    public init(folder: URL) { self.init(folder: folder, protection: [.privateKeyUsage, .userPresence]) }

    /// Tests leave out `userPresence`, so that nobody is asked for a fingerprint.
    init(folder: URL, protection: SecAccessControlCreateFlags) { (self.folder, self.protection) = (folder, protection) }

    public func accounts() -> [SavedAccount] {
        for name in names() where name.hasPrefix(".") { try? FileManager.default.removeItem(at: place.appending(path: name)) }
        var accounts = names().compactMap { account(in: place.appending(path: $0)) }
        if let older = account(in: old) {
            let same = accounts.first { $0.isNamed(older.username) }
            // One that can't be moved now can still be used where it is.
            let moved = (try? move(older, replacing: same)) ?? (same == nil ? older : nil)
            if let moved { accounts.removeAll { $0.id == moved.id }; accounts.append(moved) }
        }
        return accounts.sorted { $0.username.localizedStandardCompare($1.username) == .orderedAscending }
    }

    public func save(_ credentials: Credentials) throws -> SavedAccount {
        let saved = accounts().first { $0.isNamed(credentials.username) }
        let unfinished = place.appending(path: ".\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: unfinished) }
        try Self.write(credentials, protection, to: unfinished)
        let id = saved?.id ?? UUID().uuidString
        // The one replaced ends up in the unfinished one's place, and is deleted there.
        try rename(unfinished, to: location(of: id), swapping: saved != nil)
        return SavedAccount(id: id, username: credentials.username)
    }

    public func unlock(_ account: SavedAccount, reason: String) async throws -> Credentials {
        let own = location(of: account.id)
        // The prompt blocks its thread, so keep it off the caller's.
        return try await Task.detached {
            do {
                let context = LAContext()
                context.localizedReason = reason
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: Data(contentsOf: own.appending(path: "key")), authenticationContext: context)
                return try SealedCredentials.open(Data(contentsOf: own.appending(path: "password"))) { try key.sharedSecretFromKeyAgreement(with: $0) }
            } catch {
                throw CredentialError(error)
            }
        }.value
    }

    public func delete(_ account: SavedAccount) throws { try delete(location(of: account.id)) }

    public func deleteAll() throws {
        for folder in names().map({ place.appending(path: $0) }) + [old, place] { try delete(folder) }
    }

    private func delete(_ folder: URL) throws {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        // If it's cut off after this, the next `accounts()` finishes it.
        let unwanted = place.appending(path: ".\(UUID().uuidString)")
        let isRenamed = (try? rename(folder, to: unwanted)) != nil
        try FileManager.default.removeItem(at: isRenamed ? unwanted : folder)
    }

    private func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? [] }

    private func location(of id: String) -> URL { id == old.lastPathComponent ? old : place.appending(path: id) }

    private func account(in folder: URL) -> SavedAccount? {
        let files = ["key", "password"].map { folder.appending(path: $0).path }
        guard files.allSatisfy(FileManager.default.fileExists), let username = try? String(contentsOf: folder.appending(path: "username"), encoding: .utf8) else { return nil }
        return SavedAccount(id: folder.lastPathComponent, username: username)
    }

    /// Only a rename, so nothing has to be unlocked. `same` is there if an older version was used again since, and then the login saved last counts.
    private func move(_ older: SavedAccount, replacing same: SavedAccount?) throws -> SavedAccount {
        guard let same else {
            let id = UUID().uuidString
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try rename(old, to: location(of: id))
            return SavedAccount(id: id, username: older.username)
        }
        func date(_ account: SavedAccount) throws -> Date {
            try FileManager.default.attributesOfItem(atPath: location(of: account.id).appending(path: "password").path)[.modificationDate] as? Date ?? .distantPast
        }
        let isNewer = try date(older) > date(same)
        if isNewer { try rename(old, to: location(of: same.id), swapping: true) }
        try delete(old)
        return isNewer ? SavedAccount(id: same.id, username: older.username) : same
    }

    /// Happens at once or not at all. `FileManager` could fall back on copying.
    private func rename(_ from: URL, to: URL, swapping: Bool = false) throws {
        guard renamex_np(from.path, to.path, UInt32(swapping ? RENAME_SWAP : RENAME_EXCL)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    /// Earlier versions wrote the same files.
    static func write(_ credentials: Credentials, _ protection: SecAccessControlCreateFlags, to place: URL) throws {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, protection, &error) else {
            throw error?.takeRetainedValue() ?? CredentialError.unusable
        }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let sealed = try SealedCredentials.seal(credentials, for: key.publicKey)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        for (name, data) in [("key", key.dataRepresentation), ("password", sealed), ("username", Data(credentials.username.utf8))] {
            let file = place.appending(path: name)
            // Created private from the start, rather than restricted afterwards.
            guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            // What this replaces is deleted afterwards, so it has to be on the disk by then.
            try FileHandle(forWritingTo: file).synchronize()
        }
    }
}
