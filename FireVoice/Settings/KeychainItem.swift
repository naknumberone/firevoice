import Foundation
import Security

struct KeychainRevision: Equatable, Sendable {
    struct Rule: Hashable {
        let tags: Set<String>
        let apps: Set<Data>?
        let label: String?
        let prompt: UInt16
    }
    let id: Data
    let modified: Date
    let rules: Set<Rule>
}

enum KeychainItem {
    private static func query(_ provider: String) -> [String: Any] {
        [
            kSecUseDataProtectionKeychain as String: false,
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.firevoice.FireVoice.transcription",
            kSecAttrAccount as String: provider
        ]
    }

    private static func withoutInteraction<T>(_ operation: () throws -> T) throws -> T {
        var previous: DarwinBoolean = false
        try check(SecKeychainGetUserInteractionAllowed(&previous))
        try check(SecKeychainSetUserInteractionAllowed(false))
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try operation()
    }

    static func exists(for provider: String, in keychain: SecKeychain? = nil) throws -> Bool {
        try withoutInteraction {
            var request = query(provider)
            if let keychain { request[kSecMatchSearchList as String] = [keychain] }
            request[kSecReturnRef as String] = true
            var reference: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &reference)
            if status == errSecItemNotFound { return false }
            try check(status)
            return true
        }
    }

    // Existing credentials live in the file-based login keychain. Serialize these
    // synchronous calls on ProviderKey and restore the previous UI policy before returning.
    static func readSilently(
        for provider: String, in keychain: SecKeychain? = nil
    ) throws -> String {
        try withoutInteraction {
            guard let item = try unlockedItem(for: provider, in: keychain) else { return "" }
            var request = query(provider)
            if let keychain { request[kSecMatchSearchList as String] = [keychain] }
            request[kSecMatchItemList as String] = [item]
            return try read(request)
        }
    }

    private static func unlockedItem(for provider: String, in keychain: SecKeychain?) throws
        -> SecKeychainItem?
    {
        var request = query(provider)
        if let keychain { request[kSecMatchSearchList as String] = [keychain] }
        // Resolving a reference does not decrypt the password. Check its owning
        // keychain before requesting data: a locked legacy database can prompt on open.
        request[kSecReturnRef as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let item, CFGetTypeID(item) == SecKeychainItemGetTypeID() else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        var owner: SecKeychain?
        let reference = unsafeDowncast(item, to: SecKeychainItem.self)
        try check(SecKeychainItemCopyKeychain(reference, &owner))
        var state: SecKeychainStatus = 0
        try check(SecKeychainGetStatus(owner, &state))
        guard state & UInt32(kSecUnlockStateStatus) != 0 else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
        }
        return reference
    }

    static func revision(for provider: String, in keychain: SecKeychain? = nil) throws
        -> KeychainRevision?
    {
        try withoutInteraction {
            guard let item = try unlockedItem(for: provider, in: keychain) else { return nil }
            var result: CFTypeRef?
            var query: [String: Any] = [
                kSecUseDataProtectionKeychain as String: false,
                kSecClass as String: kSecClassGenericPassword,
                kSecMatchItemList as String: [item],
                kSecReturnAttributes as String: true,
                kSecReturnPersistentRef as String: true
            ]
            if let keychain { query[kSecMatchSearchList as String] = [keychain] }
            try check(SecItemCopyMatching(query as CFDictionary, &result))
            guard let attrs = result as? [String: Any],
                let id = attrs[kSecValuePersistentRef as String] as? Data,
                let modified = attrs[kSecAttrModificationDate as String] as? Date
            else { return nil }
            var access: SecAccess?
            try check(SecKeychainItemCopyAccess(item, &access))
            guard let access else { return nil }
            return try KeychainRevision(id: id, modified: modified, rules: readRules(access))
        }
    }

    private static func readRules(_ access: SecAccess) throws -> Set<KeychainRevision.Rule> {
        var list: CFArray?
        try check(SecAccessCopyACLList(access, &list))
        guard let entries = list as? [SecACL] else { throw decodeError }
        let relevant: Set<String> = [
            kSecACLAuthorizationAny as String, kSecACLAuthorizationDecrypt as String,
            kSecACLAuthorizationPartitionID as String
        ]
        return try Set(
            entries.compactMap { entry in
                guard let tags = SecACLCopyAuthorizations(entry) as? [String] else {
                    throw decodeError
                }
                let readTags = relevant.intersection(tags)
                guard !readTags.isEmpty else { return nil }
                var trusted: CFArray?
                var description: CFString?
                var selector = SecKeychainPromptSelector()
                try check(SecACLCopyContents(entry, &trusted, &description, &selector))
                let apps = try (trusted as? [SecTrustedApplication])?.map { app in
                    var identity: CFData?
                    try check(SecTrustedApplicationCopyData(app, &identity))
                    guard let identity else {
                        throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
                    }
                    return identity as Data
                }
                return KeychainRevision.Rule(
                    tags: readTags, apps: apps.map { Set($0) }, label: description as String?,
                    prompt: selector.rawValue)
            })
    }

    static func read(for provider: String) throws -> String {
        try read(query(provider))
    }

    private static func read(_ query: [String: Any]) throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        try check(status)
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        return key
    }

    static func save(_ key: String, for provider: String) throws {
        let request = query(provider)
        if key.isEmpty {
            let status = SecItemDelete(request as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let data = Data(key.utf8)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = request.merging(update) { _, rhs in rhs }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(item as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    private static var decodeError: NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
