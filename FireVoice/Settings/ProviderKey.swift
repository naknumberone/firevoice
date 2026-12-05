import Foundation
import Security

actor ProviderKey {
    static let shared = ProviderKey(readItem: KeychainItem.read, writeItem: KeychainItem.save)
    private let readItem: @Sendable (String) throws -> String
    private let writeItem: @Sendable (String, String) throws -> Void
    private var keys: [String: Result<String, Error>] = [:]

    init(
        readItem: @escaping @Sendable (String) throws -> String,
        writeItem: @escaping @Sendable (String, String) throws -> Void
    ) {
        self.readItem = readItem
        self.writeItem = writeItem
    }

    func prepare(for provider: String) {
        guard !Task.isCancelled else { return }
        if case .success? = keys[provider] { return }
        keys[provider] = Result { try readItem(provider) }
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

private enum KeychainItem {
    private static func query(_ provider: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.firevoice.FireVoice.transcription",
            kSecAttrAccount as String: provider
        ]
    }

    static func read(for provider: String) throws -> String {
        var request = query(provider)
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
