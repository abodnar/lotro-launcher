import CryptoKit
import Foundation
import LocalAuthentication
import Testing
@testable import LotroKit

@Suite struct CredentialSealingTests {
    let key = P256.KeyAgreement.PrivateKey()
    let credentials = Credentials(username: "someone", password: "p&ss<wörd>")

    @Test func roundTrips() throws {
        let sealed = try SealedCredentials.seal(credentials, for: key.publicKey)
        #expect(try SealedCredentials.open(sealed) { try key.sharedSecretFromKeyAgreement(with: $0) } == credentials)
    }

    @Test func hidesItsContents() throws {
        let sealed = try SealedCredentials.seal(credentials, for: key.publicKey)
        #expect(sealed.range(of: Data("someone".utf8)) == nil)
        #expect(sealed.range(of: Data(credentials.password.revealed.utf8)) == nil)
    }

    @Test func anyChangedByteIsRejected() throws {
        let sealed = try SealedCredentials.seal(credentials, for: key.publicKey)
        for index in [0, sealed.count / 2, sealed.count - 1] {
            var changed = sealed
            changed[index] ^= 1
            #expect(throws: (any Error).self) { try SealedCredentials.open(changed) { try key.sharedSecretFromKeyAgreement(with: $0) } }
        }
        #expect(throws: (any Error).self) { try SealedCredentials.open(Data()) { try key.sharedSecretFromKeyAgreement(with: $0) } }
    }

    @Test func printedCredentialsShowNoSecrets() {
        var dumped = ""
        dump(credentials, to: &dumped)
        for text in [String(describing: credentials), String(reflecting: credentials), dumped] {
            #expect(!text.contains("someone") && !text.contains(credentials.password.revealed))
        }
    }
}

/// These use the real Secure Enclave, but with keys that don't ask for a fingerprint. Many requests at once can leave all of them waiting for good.
@Suite(.serialized) struct EnclaveCredentialStoreTests {
    let temporary: TemporaryFolder, folder: URL, store: EnclaveCredentialStore
    var old: URL { folder.appending(path: "Account") }
    var place: URL { folder.appending(path: "Accounts") }

    init() throws {
        temporary = try TemporaryFolder()
        folder = temporary.url
        store = EnclaveCredentialStore(folder: folder, protection: .privateKeyUsage)
    }

    func names(in folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    func write(_ username: String, _ password: String, to place: URL) throws { try EnclaveCredentialStore.write(Credentials(username: username, password: Password(password)), .privateKeyUsage, to: place) }
    /// Every username and password, unlocked.
    func contents() async throws -> [String] {
        var found: [String] = []
        for account in store.accounts() {
            let credentials = try await store.unlock(account, reason: "test")
            #expect(credentials.username == account.username)
            found.append("\(credentials.username) \(credentials.password.revealed)")
        }
        return found
    }

    @Test func savesPrivatelyAndRemembersTheUsername() throws {
        // The app's own protection. Nothing is unlocked here.
        let store = EnclaveCredentialStore(folder: folder)
        #expect(store.accounts().isEmpty)
        let saved = try store.save(Credentials(username: "someone", password: "secret-word"))
        #expect(saved.username == "someone" && EnclaveCredentialStore(folder: folder).accounts() == [saved])
        let own = place.appending(path: saved.id)
        #expect(names(in: folder) == ["Accounts"] && names(in: place) == [saved.id] && names(in: own) == ["key", "password", "username"])
        #expect(!saved.id.contains("someone") && UUID(uuidString: saved.id) != nil)
        for name in names(in: own) {
            let file = own.appending(path: name)
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
            #expect(try Data(contentsOf: file).range(of: Data("secret-word".utf8)) == nil)
        }
    }

    @Test func everyAccountHasItsOwnKey() async throws {
        let second = try store.save(Credentials(username: "second", password: "2"))
        let first = try store.save(Credentials(username: "First", password: "1"))
        #expect(store.accounts() == [first, second])
        #expect(try await contents() == ["First 1", "second 2"])
        #expect(try Data(contentsOf: place.appending(path: "\(first.id)/key")) != Data(contentsOf: place.appending(path: "\(second.id)/key")))
        try store.delete(first)
        try store.delete(first)
        #expect(names(in: place) == [second.id])
        #expect(try await contents() == ["second 2"])
        await #expect(throws: CredentialError.unusable) { try await store.unlock(first, reason: "test") }
    }

    @Test func savingAgainReplacesThePassword() async throws {
        let before = try store.save(Credentials(username: "Someone", password: "old"))
        let after = try store.save(Credentials(username: "someONE", password: "new"))
        #expect(before.id == after.id && names(in: place) == [after.id])
        #expect(try await contents() == ["someONE new"])
    }

    @Test func deletingAllForgetsEverything() throws {
        _ = try store.save(Credentials(username: "a", password: "b"))
        _ = try store.save(Credentials(username: "c", password: "d"))
        try write("e", "f", to: old)
        try Data().write(to: folder.appending(path: "other"))
        try store.deleteAll()
        try store.deleteAll()
        #expect(store.accounts().isEmpty && names(in: folder) == ["other"])
    }

    @Test func aDamagedFileIsUnusable() async throws {
        let saved = try store.save(Credentials(username: "a", password: "b"))
        for name in ["key", "password"] { try Data("x".utf8).write(to: place.appending(path: "\(saved.id)/\(name)")) }
        await #expect(throws: CredentialError.unusable) { try await store.unlock(saved, reason: "test") }
    }

    // MARK: A login that an older version saved

    @Test func anOlderLoginMovesOver() async throws {
        try write("someone", "secret", to: old)
        let account = try #require(store.accounts().first)
        #expect(names(in: folder) == ["Accounts"] && names(in: place) == [account.id] && UUID(uuidString: account.id) != nil)
        #expect(store.accounts() == [account])
        #expect(try await contents() == ["someone secret"])
    }

    @Test func anOlderLoginMovesOverAfterAnInterruption() async throws {
        // The new folder is there, but nothing is in it yet.
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try write("someone", "secret", to: old)
        #expect(try await contents() == ["someone secret"])
        #expect(names(in: folder) == ["Accounts"])
    }

    @Test func anOlderLoginThatCannotMoveStillWorks() async throws {
        try write("someone", "secret", to: old)
        try Data().write(to: place)
        #expect(try await contents() == ["someone secret"])
        #expect(names(in: old) == ["key", "password", "username"])
    }

    @Test func anIncompleteOlderLoginIsLeftAlone() throws {
        try write("someone", "secret", to: old)
        try FileManager.default.removeItem(at: old.appending(path: "username"))
        #expect(store.accounts().isEmpty && names(in: old) == ["key", "password"])
    }

    /// Someone went back to an older version for a while, which saves in the old place again.
    @Test(arguments: [true, false]) func theLoginSavedLastCounts(oldIsNewer: Bool) async throws {
        let saved = try store.save(Credentials(username: "someone", password: "moved"))
        _ = try store.save(Credentials(username: "other", password: "x"))
        try write("Someone", "old place", to: old)
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(oldIsNewer ? 60 : -60)], ofItemAtPath: old.appending(path: "password").path)
        #expect(try await contents() == ["other x", oldIsNewer ? "Someone old place" : "someone moved"])
        #expect(store.accounts().last?.id == saved.id && names(in: folder) == ["Accounts"] && names(in: place).count == 2)
    }

    @Test func whatAnInterruptedSaveLeavesIsCleanedUp() async throws {
        let saved = try store.save(Credentials(username: "someone", password: "good"))
        // One cut off while writing, and one that was replaced but not deleted yet.
        try write("someone", "cut off", to: place.appending(path: ".1"))
        try FileManager.default.removeItem(at: place.appending(path: ".1/username"))
        try write("someone", "replaced", to: place.appending(path: ".2"))
        #expect(try await contents() == ["someone good"])
        #expect(names(in: place) == [saved.id])
    }

    /// So that one cut off while being deleted isn't left there for good, with nobody knowing.
    @Test func anAccountLeavesTheListBeforeItIsDeleted() throws {
        let saved = try store.save(Credentials(username: "someone", password: "good")), own = place.appending(path: saved.id)
        // It can be renamed, but not deleted.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: own.appending(path: "key").path)
        #expect(throws: (any Error).self) { try store.delete(saved) }
        let left = try #require(names(in: place).first)
        #expect(left.hasPrefix("."))
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: place.appending(path: "\(left)/key").path)
        #expect(store.accounts().isEmpty && names(in: place).isEmpty)
    }

    @Test func aFailedSaveKeepsWhatWasThere() async throws {
        let saved = try store.save(Credentials(username: "someone", password: "good"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: place.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place.path) }
        #expect(throws: (any Error).self) { try store.save(Credentials(username: "someone", password: "new")) }
        #expect(store.accounts() == [saved])
        #expect(try await contents() == ["someone good"])
    }

    @Test func aDeclinedPromptIsNotABrokenPassword() {
        #expect(CredentialError(LAError(.userCancel)) == .cancelled)
        #expect(CredentialError(LAError(.authenticationFailed)) == .cancelled)
        #expect(CredentialError(LAError(.passcodeNotSet)) == .unusable)
        #expect(CredentialError(CryptoKitError.authenticationFailure) == .unusable)
    }

    @Test func aPrintedAccountShowsNoName() {
        #expect(!"\(SavedAccount(id: "1", username: "someone"))".contains("someone"))
    }
}
