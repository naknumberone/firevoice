import Foundation
import Security
import Testing

@testable import FireVoice

struct FileKeychainTests {
    @Test func silentReadHandlesMissingLockedAndRestrictedItems() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let password = UUID().uuidString
        let path = directory.appendingPathComponent("fixture.keychain").path
        var item: SecKeychain?
        try check(SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &item))
        let keychain = try #require(item)
        defer { SecKeychainDelete(keychain) }

        let provider = UUID().uuidString
        let service = "local.firevoice.FireVoice.transcription"
        #expect(try KeychainItem.readSilently(for: provider, in: keychain).isEmpty)
        try check(
            SecKeychainAddGenericPassword(
                keychain, UInt32(service.utf8.count), service,
                UInt32(provider.utf8.count), provider, 7, "fixture", nil))
        #expect(try KeychainItem.readSilently(for: provider, in: keychain) == "fixture")
        let beforeLock = try #require(try KeychainItem.revision(for: provider, in: keychain))
        try check(SecKeychainLock(keychain))
        #expect(throws: NSError.self) { try KeychainItem.revision(for: provider, in: keychain) }
        #expect(
            throws: NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
        ) {
            try KeychainItem.readSilently(for: provider, in: keychain)
        }
        try check(SecKeychainUnlock(keychain, UInt32(password.utf8.count), password, true))
        #expect(try KeychainItem.readSilently(for: provider, in: keychain) == "fixture")

        #expect(try KeychainItem.revision(for: provider, in: keychain) == beforeLock)
        try verifyRestrictedItem(in: keychain, service: service, comparing: beforeLock)
    }

    private func verifyRestrictedItem(
        in keychain: SecKeychain, service: String, comparing beforeLock: KeychainRevision
    ) throws {
        var access: SecAccess?
        try check(SecAccessCreate("Fire Voice test" as CFString, [] as CFArray, &access))
        let restricted = UUID().uuidString
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: restricted, kSecValueData as String: Data("fixture".utf8),
            kSecUseKeychain as String: keychain, kSecAttrAccess as String: try #require(access)
        ]
        try check(SecItemAdd(query as CFDictionary, nil))
        let restrictedRevision = try #require(
            try KeychainItem.revision(for: restricted, in: keychain))
        #expect(restrictedRevision.rules != beforeLock.rules)
        do {
            _ = try KeychainItem.readSilently(for: restricted, in: keychain)
            Issue.record("A restricted item was readable without confirmation.")
        } catch {
            let error = error as NSError
            #expect(error.domain == NSOSStatusErrorDomain)
            #expect(
                [errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired].contains(
                    OSStatus(error.code)))
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
