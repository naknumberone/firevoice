import Foundation
import Security
import os

actor ProviderKey {
    static let shared = ProviderKey(
        readItem: KeychainItem.read, writeItem: KeychainItem.save,
        silentRead: { try KeychainItem.readSilently(for: $0) },
        revision: { try KeychainItem.revision(for: $0) },
        containsItem: { try KeychainItem.exists(for: $0) })
    private let silentRead: @Sendable (String) throws -> String
    private let revision: @Sendable (String) throws -> KeychainRevision?
    private let containsItem: @Sendable (String) throws -> Bool
    private var oneTimeReads: [String: KeychainRevision] = [:]
    private let readItem: @Sendable (String) throws -> String
    private let writeItem: @Sendable (String, String) throws -> Void
    // The gesture handler only snapshots already prepared credentials. Keychain I/O stays on this actor.
    private let keys = OSAllocatedUnfairLock(initialState: [String: Result<String, Error>]())

    init(
        readItem: @escaping @Sendable (String) throws -> String,
        writeItem: @escaping @Sendable (String, String) throws -> Void,
        silentRead: (@Sendable (String) throws -> String)? = nil,
        revision: @escaping @Sendable (String) throws -> KeychainRevision? = { _ in nil },
        containsItem: @escaping @Sendable (String) throws -> Bool = { _ in false }
    ) {
        self.revision = revision
        self.containsItem = containsItem
        self.readItem = readItem
        self.silentRead = silentRead ?? readItem
        self.writeItem = writeItem
    }

    func hasOnlySonioxCredential() throws -> Bool {
        try containsItem("soniox") && !containsItem("openai")
    }

    @discardableResult
    func prepare(for provider: String, allowInteraction: Bool = false) -> Result<Void, Error> {
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        let result = Result { try (allowInteraction ? readItem : silentRead)(provider) }
        oneTimeReads[provider] = nil
        if allowInteraction, case .success(let key) = result, !key.isEmpty {
            rememberOneTimeRead(for: provider)
        }
        keys.withLock { $0[provider] = result }
        return result.map { _ in () }
    }

    // A one-time read supplies a key for the running session. A second read can
    // require consent even when nothing about that item or its access has changed.
    func revalidate(for provider: String) -> Result<Void, Error> {
        if let original = oneTimeReads[provider], (try? revision(provider)) == original {
            return .success(())
        }
        return prepare(for: provider)
    }

    private func rememberOneTimeRead(for provider: String) {
        // Only a read that already needed consent at the time of the successful
        // user action can be reused. A later denial of previously silent access
        // must always take the user back to Keychain setup.
        guard let original = try? revision(provider) else { return }
        do {
            _ = try silentRead(provider)
        } catch  where Self.needsConsent(error) {
            oneTimeReads[provider] = original
        } catch {
            // Unknown status: use a fresh, noninteractive read on the next check.
        }
    }

    private static func needsConsent(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSOSStatusErrorDomain
            && [errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired]
                .contains(OSStatus(truncatingIfNeeded: error.code))
    }

    nonisolated func read(for provider: String) throws -> String {
        try keys.withLock { try $0[provider]?.get() ?? "" }
    }

    func save(_ value: String, for provider: String) throws {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try writeItem(key, provider)
        oneTimeReads[provider] = nil
        keys.withLock { $0[provider] = .success(key) }
        if !key.isEmpty { rememberOneTimeRead(for: provider) }
    }
}
