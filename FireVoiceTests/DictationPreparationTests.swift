import Foundation
import Security
import Testing

@testable import FireVoice

@MainActor
struct DictationPreparationTests {
    @Test(arguments: [false, true])
    func knownConfigurationErrorsDoNotStartRecording(invalidTerm: Bool) async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        let keys = TestKeychain().makeStore()
        try await keys.save(invalidTerm ? "fixture" : "", for: "openai")
        if invalidTerm { settings.saveTerm("List<T>", replacing: nil) }
        let microphone = StubMicrophone {}
        let panel = SilentPanel()
        let controller = DictationController(
            settings: settings, panel: panel, microphone: { microphone }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: FakeDestination()) })
        controller.startInput(keys: keys, preparedProvider: "openai")
        controller.handle(.arm)
        #expect(!panel.isVisible)
        #expect(controller.errors.entries.isEmpty)
        controller.handle(.hold)
        #expect(controller.errors.entries.count == 1)
        let entry = try #require(controller.errors.entries.first)
        #expect(entry.message.contains(invalidTerm ? "Dictionary" : "API key"))
        #expect(!entry.message.contains("List<T>"))
        #expect(entry.source == (invalidTerm ? "Dictionary" : "Transcription settings"))
        #expect(microphone.sampleRate == nil)
        guard case .error = panel.content else {
            Issue.record("Expected an error before recording")
            return
        }
        controller.shutdown()
    }
    @Test func microphoneStartFailureReportsMicrophoneAsItsSource() async throws {
        let controller = DictationController(
            settings: try DictationLifecycleTests().isolatedSettings(),
            providers: [StubProvider(sessions: [])],
            panel: SilentPanel(),
            microphone: { StubMicrophone { throw CocoaError(.fileReadNoPermission) } },
            secureInput: { false },
            insertion: { _ in TextInsertion(destination: FakeDestination()) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        let entry = try #require(controller.errors.entries.first)
        #expect(entry.source == "Microphone" && entry.session != nil)
    }

    @Test func interruptedKeyboardReportsTheActiveDictationSession() async throws {
        let log = DiagnosticCapture()
        let controller = DictationController(
            settings: try DictationLifecycleTests().isolatedSettings(),
            providers: [StubProvider(session: MemorySession())], panel: SilentPanel(),
            microphone: { StubMicrophone {} }, secureInput: { false }, trace: log.trace,
            insertion: { _ in TextInsertion(destination: FakeDestination()) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        let session = try #require(
            log.entries.first(where: { $0.text.hasPrefix("attempt.armed") })?.session)
        controller.keyboard.handleDisabledTap(.tapDisabledByTimeout) {}
        try await waitFor { !controller.errors.entries.isEmpty }
        #expect(controller.errors.entries.first?.session == session)
    }

    @Test func hittingFileLimitSubmitsTheRecordingWithoutReportingAnError() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        settings.providerID = "soniox"
        let provider = StubProvider(sessions: [])
        provider.maxRecordingBytes = 48
        var uploads = 0
        provider.transcribeFile = { url, _ in
            uploads += 1
            let data = try Data(contentsOf: url)
            #expect(data.count == 48)
            #expect(data.suffix(4) == Data([1, 2, 3, 4]))
            return "finished"
        }
        let microphone = StubMicrophone(initialPCM: nil) {}
        let panel = SilentPanel()
        let field = FakeDestination()
        let controller = DictationController(
            settings: settings, providers: [provider], panel: panel,
            microphone: { microphone }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.handsFree)
        microphone.output.continuation.yield(Data([1, 2, 3, 4, 5, 6]))
        try await waitFor { !panel.isVisible && field.state?.value == "finished" }
        controller.handle(.finish)
        #expect(uploads == 1)
        #expect(controller.errors.entries.isEmpty)
        if case .terminated = microphone.output.continuation.yield(Data([7, 8])) {
            return
        }
        Issue.record("The microphone kept recording after reaching the file limit")
    }

    @Test func providerRejectionDoesNotPersistEchoedRequestData() throws {
        let history = ErrorHistory()
        let secret = "private request data"
        let data = Data(#"{"type":"error","error":{"message":"private request data"}}"#.utf8)
        do {
            _ = try OpenAIEvent.decode(data)
            Issue.record("Expected an error")
        } catch {
            #expect(error.localizedDescription == secret)
            history.record(source: "OpenAI", error: error)
        }
        let http = TranscriptionHTTP.Failure(status: 401, errorDescription: secret)
        history.record(source: "OpenAI", error: http)
        #expect(history.entries.count == 2)
        #expect(history.entries.first?.message.contains("401") == true)
        #expect(history.entries.allSatisfy { !$0.message.contains(secret) })
    }

    @Test func switchingBackKeepsUnchangedOneTimeGrant() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        let controller = DictationController(settings: settings)
        let stamp = KeychainRevision(id: Data([1]), modified: Date(), rules: [])
        let keys = ProviderKey(
            readItem: { _ in "fixture" }, writeItem: { _, _ in },
            silentRead: { id in
                if id == "openai" {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
                }
                return "soniox-fixture"
            }, revision: { _ in stamp })
        let flow = OnboardingFlow(controller: controller, defaults: defaults, keys: keys) {
            .init(microphone: .authorized, accessibility: true)
        }
        flow.begin()
        await flow.accessKeychain()
        settings.providerID = "soniox"
        try await waitFor { controller.inputAvailable }
        settings.providerID = "openai"
        try await waitFor { controller.inputAvailable || flow.step == .keychain }
        #expect(flow.step == nil)
        #expect(controller.inputAvailable)
        controller.shutdown()
    }
}
