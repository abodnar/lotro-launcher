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
        #expect(sealed.range(of: Data(credentials.password.utf8)) == nil)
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
            #expect(!text.contains("someone") && !text.contains(credentials.password))
        }
    }
}

/// These use the real Secure Enclave, but never unlock, which would ask for a fingerprint.
@Suite struct EnclaveCredentialStoreTests {
    @Test func savesPrivatelyAndRemembersTheUsername() throws {
        let folder = try TemporaryFolder(), place = folder.url.appending(path: "Account")
        let store = EnclaveCredentialStore(folder: place)
        #expect(store.savedUsername() == nil)
        try store.save(Credentials(username: "someone", password: "secret-word"))
        #expect(EnclaveCredentialStore(folder: place).savedUsername() == "someone")
        for name in try FileManager.default.contentsOfDirectory(atPath: place.path) {
            let file = place.appending(path: name)
            #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
            #expect(try Data(contentsOf: file).range(of: Data("secret-word".utf8)) == nil)
        }
    }

    @Test func deletingForgetsEverything() async throws {
        let folder = try TemporaryFolder()
        let store = EnclaveCredentialStore(folder: folder.url)
        try store.save(Credentials(username: "a", password: "b"))
        try store.delete()
        try store.delete()
        #expect(store.savedUsername() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
        await #expect(throws: CredentialError.unusable) { try await store.unlock(reason: "test") }
    }

    @Test func aDamagedFileIsUnusable() async throws {
        let folder = try TemporaryFolder()
        let store = EnclaveCredentialStore(folder: folder.url)
        try store.save(Credentials(username: "a", password: "b"))
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.url.path) { try Data("x".utf8).write(to: folder.url.appending(path: name)) }
        await #expect(throws: CredentialError.unusable) { try await store.unlock(reason: "test") }
    }

    @Test func aDeclinedPromptIsNotABrokenPassword() {
        #expect(CredentialError(LAError(.userCancel)) == .cancelled)
        #expect(CredentialError(LAError(.authenticationFailed)) == .cancelled)
        #expect(CredentialError(LAError(.passcodeNotSet)) == .unusable)
        #expect(CredentialError(CryptoKitError.authenticationFailure) == .unusable)
    }
}
