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
        let controller = DictationController(settings: settings)
        controller.startInput(keys: keys)
        for id in ["openai", "soniox"] {
            settings.providerID = id
            try await waitFor {
                controller.inputAvailable && backend.state.withLock { $0.reads[id] != nil }
            }
            if id == "openai" { #expect(backend.state.withLock { $0.reads } == ["openai": 1]) }
        }
        #expect(backend.state.withLock { $0.reads } == ["openai": 1, "soniox": 1])
    }

    @MainActor @Test func pendingPromptBlocksInputAcrossShutdown() async throws {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let keys = ProviderKey(
            readItem: { _ in
                entered.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 5)
                return "fixture"
            }, writeItem: { _, _ in })
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let log = DiagnosticCapture()
        var captures = 0
        let controller = DictationController(
            settings: settings,
            microphone: { StubMicrophone { Issue.record("Started microphone") } },
            secureInput: { false }, trace: log.trace,
            insertion: { _ in
                captures += 1
                return nil
            })
        #expect(!controller.inputAvailable)
        controller.startInput(keys: keys)
        try await waitFor { entered.withLock { $0 } }
        #expect(!controller.inputAvailable)
        #expect(controller.refreshKeyboard() == .unavailable)
        controller.handle(.arm)
        #expect(captures == 0)
        controller.shutdown()
        release.signal()
        try await waitFor { log.entries.contains { $0.text == "keychain.end" } }
        #expect(!controller.inputAvailable)
    }

    @MainActor @Test(arguments: [false, true])
    func writeCompletionRestoresInputAndPreparesLatestSelection(denied: Bool) async throws {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let backend = TestKeychain()
        let keys = ProviderKey(
            readItem: { id in
                backend.state.withLock { $0.reads[id, default: 0] += 1 }
                return "fixture"
            },
            writeItem: { _, _ in
                entered.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 5)
                if denied { throw TestKeychain.Denied() }
            })
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        settings.providerID = "soniox"
        let controller = DictationController(settings: settings)
        controller.startInput(keys: keys)
        try await waitFor { controller.inputAvailable }
        let write = Task { try await controller.saveKey("fixture", for: "soniox") }
        try await waitFor { entered.withLock { $0 } }
        settings.providerID = "openai"
        #expect(!controller.inputAvailable)
        #expect(backend.state.withLock { $0.reads["openai"] } == nil)
        release.signal()
        if denied {
            await #expect(throws: TestKeychain.Denied.self) { try await write.value }
        } else {
            try await write.value
        }
        try await waitFor { controller.inputAvailable }
        #expect(backend.state.withLock { $0.reads["openai"] } == 1)
        controller.shutdown()
    }

    @Test func bundleProhibitsSimultaneousLaunches() {
        #expect(
            Bundle.main.object(forInfoDictionaryKey: "LSMultipleInstancesProhibited") as? Bool
                == true)
    }

    @Test func unpreparedKeyIsEmptyWithoutAKeychainRead() throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        #expect(try keys.read(for: "openai") == "")
        #expect(backend.state.withLock { $0.reads.isEmpty })
    }

    @Test func savingTrimsAndCachesTheKey() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        try await keys.save("  replacement\n", for: "openai")
        #expect(try keys.read(for: "openai") == "replacement")
        #expect(backend.state.withLock { $0.items["openai"] } == "replacement")
        #expect(backend.state.withLock { $0.reads.isEmpty })
    }

    @Test func rejectedReplacementKeepsThePreparedKey() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        try await keys.prepare(for: "openai").get()
        backend.state.withLock { $0.denyWrites = true }
        await #expect(throws: TestKeychain.Denied.self) {
            try await keys.save("unsaved", for: "openai")
        }
        #expect(try keys.read(for: "openai") == "first")
    }

    @Test func removingTheKeyClearsItsCachedValue() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        try await keys.prepare(for: "openai").get()
        try await keys.save("", for: "openai")
        #expect(try keys.read(for: "openai") == "")
        #expect(backend.state.withLock { $0.items["openai"] } == nil)
    }

    @Test func removingOneProviderPreservesTheOtherProvidersKey() async throws {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        try await keys.prepare(for: "soniox").get()
        try await keys.save("", for: "openai")
        #expect(try keys.read(for: "soniox") == "other")
        #expect(backend.state.withLock { $0.items["soniox"] } == "other")
    }

    @Test func denialIsReusedUntilExplicitPreparationOrSave() async throws {
        let backend = TestKeychain()
        backend.state.withLock { $0.denyReads = true }
        let keys = backend.makeStore()
        await keys.prepare(for: "openai")
        #expect(throws: TestKeychain.Denied.self) { try keys.read(for: "openai") }
        backend.state.withLock { $0.denyReads = false }
        #expect(throws: TestKeychain.Denied.self) { try keys.read(for: "openai") }
        #expect(backend.state.withLock { $0.reads["openai"] } == 1)
        await keys.prepare(for: "openai")
        #expect(try keys.read(for: "openai") == "first")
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

@MainActor
extension DictationController {
    func prepareTestInput() async {
        let keys = TestKeychain().makeStore()
        _ = await keys.prepare(for: settings.providerID)
        startInput(keys: keys, preparedProvider: settings.providerID)
    }
}
