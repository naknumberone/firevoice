import Foundation
import Testing
import os

@testable import FireVoice

struct ProviderKeyTests {
    @MainActor @Test func launchPreparesOnlyTheSelectedProviderAndSwitchPreparesTheNext()
        async throws
    {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        settings.providerID = "openai"
        let backend = TestKeychain()
        let keys = backend.makeStore()
        let delegate = VoiceAppDelegate()
        delegate.observeProviderSelection(settings, keys: keys)
        for id in ["openai", "soniox"] {
            settings.providerID = id
            let deadline = ContinuousClock.now + .seconds(2)
            while backend.state.withLock({ $0.reads[id] == nil }), ContinuousClock.now < deadline {
                await Task.yield()
            }
            if id == "openai" { #expect(backend.state.withLock { $0.reads } == ["openai": 1]) }
            _ = try await keys.read(for: id)
        }
        #expect(backend.state.withLock { $0.reads } == ["openai": 1, "soniox": 1])
    }

    @Test func dictationCannotStartAKeychainPromptEvenBeforePreparation() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        _ = try? await keys.read(for: "openai")
        #expect(backend.state.withLock { $0.reads.isEmpty })
    }

    @Test func savingReplacingAndRemovingCannotReuseAnOldKey() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        try await keys.save("  replacement\n", for: "openai")
        #expect(try await keys.read(for: "openai") == "replacement")
        #expect(backend.state.withLock { $0.items["openai"] } == "replacement")
        #expect(backend.state.withLock { $0.reads.isEmpty })
        backend.state.withLock { $0.denyWrites = true }
        await #expect(throws: TestKeychain.Denied.self) {
            try await keys.save("unsaved", for: "openai")
        }
        #expect(try await keys.read(for: "openai") == "replacement")
        backend.state.withLock { $0.denyWrites = false }
        try await keys.save("", for: "openai")
        #expect(try await keys.read(for: "openai") == "")
        #expect(backend.state.withLock { $0.items["openai"] } == nil)
        await keys.prepare(for: "soniox")
        #expect(try await keys.read(for: "soniox") == "other")
    }

    @Test func denialIsReusedUntilExplicitPreparationOrSave() async throws {
        let backend = TestKeychain()
        backend.state.withLock { $0.denyReads = true }
        let keys = backend.makeStore()
        await keys.prepare(for: "openai")
        await #expect(throws: TestKeychain.Denied.self) { try await keys.read(for: "openai") }
        backend.state.withLock { $0.denyReads = false }
        await #expect(throws: TestKeychain.Denied.self) { try await keys.read(for: "openai") }
        #expect(backend.state.withLock { $0.reads["openai"] } == 1)
        await keys.prepare(for: "openai")
        #expect(try await keys.read(for: "openai") == "first")
        #expect(backend.state.withLock { $0.reads["openai"] } == 2)
    }
}

struct TestKeychain: Sendable {
    struct Denied: Error {}
    struct State {
        var items = ["openai": "first", "soniox": "other"]
        var reads: [String: Int] = [:]
        var denyReads = false
        var denyWrites = false
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func makeStore() -> ProviderKey {
        ProviderKey(
            readItem: { id in
                try state.withLock {
                    $0.reads[id, default: 0] += 1
                    if $0.denyReads { throw Denied() }
                    return $0.items[id] ?? ""
                }
            },
            writeItem: { key, id in
                try state.withLock {
                    if $0.denyWrites { throw Denied() }
                    $0.items[id] = key.isEmpty ? nil : key
                }
            })
    }
}
