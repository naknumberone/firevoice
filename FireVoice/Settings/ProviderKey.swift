import Foundation
import Security

actor ProviderKey {
    static let shared = ProviderKey(
        readItem: KeychainItem.read, writeItem: KeychainItem.save,
        silentRead: { try KeychainItem.readSilently(for: $0) })
    private let silentRead: @Sendable (String) throws -> String
    private let readItem: @Sendable (String) throws -> String
    private let writeItem: @Sendable (String, String) throws -> Void
    private var keys: [String: Result<String, Error>] = [:]

    init(
        readItem: @escaping @Sendable (String) throws -> String,
        writeItem: @escaping @Sendable (String, String) throws -> Void,
        silentRead: (@Sendable (String) throws -> String)? = nil
    ) {
        self.readItem = readItem
        self.silentRead = silentRead ?? readItem
        self.writeItem = writeItem
    }

    @discardableResult
    func prepare(for provider: String, allowInteraction: Bool = false) -> Result<Void, Error> {
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        let result = Result { try (allowInteraction ? readItem : silentRead)(provider) }
        keys[provider] = result
        return result.map { _ in () }
    }

    func read(for provider: String) throws -> String {
        try keys[provider]?.get() ?? ""
    }

    func save(_ value: String, for provider: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try writeItem(key, provider)
        keys[provider] = .success(key)
    }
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

    // Existing credentials live in the file-based login keychain. Serialize these
    // synchronous calls on ProviderKey and restore the previous UI policy before returning.
    static func readSilently(
        for provider: String, in keychain: SecKeychain? = nil
    ) throws -> String {
        var previous: DarwinBoolean = false
        try check(SecKeychainGetUserInteractionAllowed(&previous))
        try check(SecKeychainSetUserInteractionAllowed(false))
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        var request = query(provider)
        if let keychain { request[kSecMatchSearchList as String] = [keychain] }
        // Resolving a reference does not decrypt the password. Check its owning
        // keychain before requesting data: a locked legacy database can prompt on open.
        request[kSecReturnRef as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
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
        request.removeValue(forKey: kSecReturnRef as String)
        request[kSecMatchItemList as String] = [item]
        return try read(request)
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

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
