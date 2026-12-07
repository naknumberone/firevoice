import Foundation
import Testing

@testable import FireVoice

@MainActor
struct HistoryIntegrationTests {
    @Test func startingTheNextDictationKeepsThePreviousResultInHistory() async throws {
        let provider = StubProvider(sessions: [])
        var firstResponse: CheckedContinuation<String, Never>?
        var calls = 0
        provider.transcribeFile = { _, _ in
            calls += 1
            if calls == 1 { return await withCheckedContinuation { firstResponse = $0 } }
            return "Second"
        }
        let settings = try DictationLifecycleTests().isolatedSettings()
        settings.livePolicy = .never
        let field = PasteSpy()
        let controller = DictationController(
            settings: settings, providers: [provider], panel: SilentPanel(),
            microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { field.insertion })
        defer { controller.shutdown() }
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await waitFor { firstResponse != nil }
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await waitFor { field.phrases == ["Second"] }
        firstResponse?.resume(returning: "First")
        try await waitFor { controller.history.entries.count == 2 }
        #expect(controller.history.entries.compactMap(\.transcript) == ["Second", "First"])
        #expect(field.phrases == ["Second"])
    }

    @Test(arguments: [false, true])
    func recognizedTextIsSavedWithOrWithoutAnInsertionTarget(targetAvailable: Bool) async throws {
        let provider = StubProvider(sessions: [])
        provider.transcribeFile = { _, _ in "Recognized words" }
        let settings = try DictationLifecycleTests().isolatedSettings()
        settings.livePolicy = .never
        let field = PasteSpy()
        let controller = DictationController(
            settings: settings, providers: [provider], panel: SilentPanel(),
            microphone: { StubMicrophone(initialPCM: Data([1, 2, 3, 4])) {} },
            secureInput: { false },
            insertion: { targetAvailable ? field.insertion : nil })
        defer { controller.shutdown() }
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await waitFor { !field.phrases.isEmpty || !controller.errors.entries.isEmpty }
        let entry = try #require(controller.history.entries.first)
        #expect(entry.duration == 2 / provider.sampleRate)
        #expect(entry.transcript == "Recognized words")
        #expect(field.phrases == (targetAvailable ? ["Recognized words"] : []))
        #expect(
            !FileManager.default.fileExists(atPath: controller.history.audioURL(for: entry).path))
    }

    @Test func retryUsesTheOriginalAudioAndProviderWithoutPasting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationHistory(directory: directory)
        let settings = try DictationLifecycleTests().isolatedSettings()
        settings.livePolicy = .never
        settings.saveTerm("SwiftUI", replacing: nil)
        let provider = StubProvider(sessions: [])
        let insertion = PasteSpy()
        let microphone = StubMicrophone(initialPCM: Data([1, 2, 3, 4])) {}
        let controller = DictationController(
            settings: settings, history: store, providers: [provider, OpenAIProvider()],
            panel: SilentPanel(), microphone: { microphone }, secureInput: { false },
            insertion: { insertion.insertion })
        defer { controller.shutdown() }
        let backend = TestKeychain()
        let keys = backend.makeStore()
        _ = await keys.prepare(for: provider.id)
        controller.startInput(keys: keys, preparedProvider: provider.id)
        provider.transcribeFile = { _, _ in throw URLError(.timedOut) }
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await waitFor { store.entries.count == 1 }
        let entry = try #require(store.entries.first)
        #expect(entry.duration == 2 / provider.sampleRate)
        #expect(entry.id == controller.errors.entries.first?.session)

        settings.providerID = "openai"
        settings.saveTerm("Another term", replacing: nil)
        backend.state.withLock { $0.items.removeValue(forKey: provider.id) }
        await controller.retryHistory(entry)
        #expect(store.entries.first?.message.contains("API key") == true)
        #expect(FileManager.default.fileExists(atPath: store.audioURL(for: entry).path))
        backend.state.withLock { $0.items[provider.id] = "replacement-key" }
        provider.transcribeFile = { url, options in
            let wave = try Data(contentsOf: url)
            #expect(wave.suffix(4) == Data([1, 2, 3, 4]))
            #expect(options.terms == ["SwiftUI"])
            #expect(options.languages == ["ru", "en"])
            return "Recovered words"
        }
        await controller.retryHistory(entry)
        #expect(store.entries.first?.transcript == "Recovered words")
        #expect(insertion.phrases.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.audioURL(for: entry).path))
    }

    @Test func longLiveDictationCanBeRecoveredBeyondTheFileUploadLimit() async throws {
        let failed = MemorySession()
        let retry = MemorySession()
        let provider = StubProvider(sessions: [failed, retry])
        provider.maxRecordingBytes = WaveRecording.fileBytes(forSampleCount: 1)
        let samples = Data([1, 2, 3, 4, 5, 6])
        let settings = try DictationLifecycleTests().isolatedSettings()
        let field = PasteSpy()
        let controller = DictationController(
            settings: settings, providers: [provider], panel: SilentPanel(),
            microphone: { StubMicrophone(initialPCM: samples) {} }, secureInput: { false },
            insertion: { field.insertion })
        defer { controller.shutdown() }
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        try await waitFor { failed.sent.reduce(Data(), +) == samples }
        failed.output.continuation.finish(throwing: URLError(.networkConnectionLost))
        controller.handle(.finish)
        try await waitFor { !controller.history.entries.isEmpty }
        let entry = try #require(controller.history.entries.first)
        await controller.retryHistory(entry)
        #expect(retry.sent.reduce(Data(), +) == samples)
        #expect(controller.history.entries.first?.transcript == "finished")
        #expect(field.phrases.isEmpty)
    }
}
