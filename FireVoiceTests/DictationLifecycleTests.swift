import Foundation
import Testing

@testable import FireVoice

@MainActor
struct DictationLifecycleTests {
    @Test(arguments: [false, true])
    func switchingProviderAffectsOnlyTheNextRecording(handsFree: Bool) async throws {
        let settings = try isolatedSettings()
        settings.providerID = "openai"
        let field = FakeDestination()
        field.state = FieldState(value: "Use old", range: NSRange(location: 4, length: 3))
        let socket = FixtureSocket()
        let openAI = OpenAIProvider(socket: { _ in socket })
        let soniox = MemorySession()
        let openAIMicrophone = StubMicrophone {}
        let sonioxMicrophone = StubMicrophone {}
        var microphones = [openAIMicrophone, sonioxMicrophone]
        let controller = DictationController(
            settings: settings, providers: [openAI, StubProvider(session: soniox)],
            panel: SilentPanel(), microphone: { microphones.removeFirst() }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })

        let backend = TestKeychain()
        controller.startInput(keys: backend.makeStore())
        try await waitFor { controller.inputAvailable }

        controller.handle(.arm)
        #expect(openAIMicrophone.sampleRate == 24_000)
        controller.handle(handsFree ? .handsFree : .hold)
        openAIMicrophone.output.continuation.yield(Data([1, 2]))
        settings.providerID = "soniox"
        #expect(backend.state.withLock { $0.reads["soniox"] } == nil)
        #expect(controller.inputAvailable)
        controller.handle(.finish)
        try await waitFor { field.state?.value == "Use SwiftUI" }
        #expect(field.state?.value == "Use SwiftUI")
        #expect(field.writes == 1)
        try await waitFor {
            controller.inputAvailable && backend.state.withLock { $0.reads["soniox"] == 1 }
        }

        controller.handle(.arm)
        #expect(sonioxMicrophone.sampleRate == 16_000)
        controller.handle(.hold)
        controller.handle(.finish)
        try await soniox.untilCancelled()
        try await waitFor { controller.recoverableText == "finished" }
        #expect(controller.recoverableText == "finished")
    }

    @Test func secureInputAppearingDuringTargetCapturePreventsMicrophoneStart() async throws {
        let session = MemorySession()
        let microphone = StubMicrophone {}
        let panel = SilentPanel()
        var secure = false
        let controller = DictationController(
            settings: try isolatedSettings(),
            providers: [StubProvider(session: session)], panel: panel,
            microphone: { microphone }, secureInput: { secure },
            insertion: { _ in
                secure = true
                return nil
            })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        #expect(microphone.sampleRate == nil)
        #expect(!panel.isVisible)
    }

    @Test(arguments: [ActivationGesture.Action.hold, .handsFree])
    func missingFieldShowsErrorBeforeRecordingAndAllowsRetry(_ activation: ActivationGesture.Action)
        async throws
    {
        let session = MemorySession()
        let provider = StubProvider(session: session)
        let panel = SilentPanel()
        let field = FakeDestination()
        field.state = nil
        var starts = 0
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [provider], panel: panel,
            microphone: { StubMicrophone { starts += 1 } }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })

        await controller.prepareTestInput()
        controller.handle(.arm)
        #expect(!panel.isVisible)
        controller.handle(activation)
        #expect(panel.isVisible)
        guard case .error = panel.content else {
            Issue.record("Expected the error indicator at activation")
            return
        }
        #expect(controller.errors.entries.first?.source == "Text insertion")
        controller.handle(.finish)
        #expect(starts == 0)
        #expect(provider.sessions.count == 1)

        field.state = FieldState(value: "", range: NSRange(location: 0, length: 0))
        controller.handle(.arm)
        controller.handle(activation)
        controller.handle(.finish)
        try await waitFor { field.state?.value == "finished" }
        #expect(starts == 1)
    }

    @Test func traceIdentifiesDeliveryOutcomeWithoutSavingPrivateText() async throws {
        let log = DiagnosticCapture()
        let session = MemorySession()
        session.sendFinal = false
        let panel = SilentPanel()
        let draft = "DRAFT_4179"
        let final = "FINAL_3826"
        let document = "DOCUMENT_2964"
        let field = FakeDestination()
        field.state = FieldState(value: document, range: NSRange(location: 0, length: 0))
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            trace: log.trace,
            insertion: { trace in
                TextInsertion(destination: field, trace: trace)
            })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        session.output.continuation.yield(.preview(draft))
        try await waitFor { panel.text == draft }
        controller.handle(.finish)
        try await session.untilAudioEnds()
        session.output.continuation.yield(.final(final))
        try await waitFor { !panel.isVisible }
        let entries = log.entries
        let armed = try #require(entries.first { $0.text.hasPrefix("attempt.armed ") }?.session)
        let delivered = try #require(entries.first { $0.text == "delivery.inserted" }?.session)
        #expect(delivered == armed)
        for marker in [draft, final, document] {
            #expect(!entries.contains { $0.text.contains(marker) })
        }
    }

    func isolatedSettings() throws -> VoiceSettings {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.providerID = "soniox"
        settings.livePolicy = .always
        return settings
    }

    @Test func cancellingDictationLeavesTheSelectionIntact() async throws {
        let session = MemorySession()
        let field = FakeDestination()
        let original = FieldState(value: "Use old", range: NSRange(location: 4, length: 3))
        field.state = original
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.handsFree)
        session.output.continuation.yield(.preview("new"))
        try await waitFor { panel.text == "new" }
        controller.handle(.cancel)
        try await session.untilCancelled()
        #expect(field.state == original)
        #expect(field.writes == 0)
    }

    @Test(arguments: [false, true])
    func selectionIsReplacedOnlyWithTheCompletedDictation(handsFree: Bool) async throws {
        let session = MemorySession()
        session.sendFinal = false
        let field = FakeDestination()
        let original = FieldState(value: "Use 🧪 here", range: NSRange(location: 4, length: 2))
        field.state = original
        let panel = SilentPanel()
        let settings = try isolatedSettings()
        let controller = DictationController(
            settings: settings, providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(handsFree ? .handsFree : .hold)
        session.output.continuation.yield(.preview("web"))
        try await waitFor { panel.text == "web" }
        #expect(field.state == original)
        controller.handle(.finish)
        try await session.untilAudioEnds()
        session.output.continuation.yield(.final("WebSocket"))
        try await session.untilCancelled()
        try await waitFor { !panel.isVisible }
        #expect(!panel.isVisible)
        #expect(
            field.state
                == FieldState(value: "Use WebSocket here", range: NSRange(location: 13, length: 0)))
        #expect(field.writes == 1)
    }

    @Test(arguments: ["", "   ", "\n"])
    func silentFinalPreservesTheSelectionWithoutAnInsertionError(_ final: String) async throws {
        let session = MemorySession()
        session.sendFinal = false
        let field = FakeDestination()
        let original = FieldState(value: "Use old!", range: NSRange(location: 4, length: 3))
        field.state = original
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await session.untilAudioEnds()
        session.output.continuation.yield(.final(final))
        try await waitFor { !panel.isVisible }
        #expect(field.state == original)
        #expect(field.writes == 0 && field.pastes == 0)
        #expect(controller.errors.entries.isEmpty)
    }

    @Test func failedInsertionClosesPanelAndKeepsFinalText() async throws {
        let session = MemorySession()
        let field = FakeDestination()
        field.writeResult = false
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        session.output.continuation.yield(.preview("draft"))
        try await waitFor { panel.text == "draft" }
        controller.handle(.finish)
        try await waitFor { !panel.isVisible }
        #expect(field.writes == 1)
        #expect(controller.errors.entries.map(\.source) == ["Text insertion"])
        #expect(controller.recoverableText == "finished")
    }

}

extension DictationLifecycleTests {
    @Test(arguments: LivePolicy.allCases, [false, true])
    func chosenPolicyRoutesOneRecording(policy: LivePolicy, handsFree: Bool) async throws {
        let settings = try isolatedSettings()
        settings.livePolicy = policy
        let microphone = StubMicrophone {}
        let session = MemorySession()
        let provider = StubProvider(session: session)
        var uploads = 0
        provider.transcribeFile = { url, options in
            uploads += 1
            let wave = try Data(contentsOf: url)
            #expect(wave.prefix(4) == Data("RIFF".utf8))
            #expect(wave.suffix(4) == Data([1, 2, 3, 4]))
            #expect(options.languages == ["ru", "en"])
            return "recorded"
        }
        let controller = DictationController(
            settings: settings, providers: [provider], panel: SilentPanel(),
            microphone: { microphone }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: FakeDestination()) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        settings.livePolicy = policy == .always ? .never : .always
        controller.handle(handsFree ? .handsFree : .hold)
        microphone.output.continuation.yield(Data([1, 2, 3, 4]))
        #expect(uploads == 0)
        controller.handle(.finish)
        let live = policy == .always || (policy == .handsFree && handsFree)
        try await waitFor { controller.recoverableText == (live ? "finished" : "recorded") }
        #expect(uploads == (live ? 0 : 1))
        #expect(provider.sessions.count == (live ? 0 : 1))
    }

    @Test func wordNavigationPreservesPendingFinal() async throws {
        let session = MemorySession()
        session.sendFinal = false
        let field = FakeDestination()
        let panel = SilentPanel()
        var steps: [String] = []
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel,
            microphone: { StubMicrophone { steps.append("microphone") } }, secureInput: { false },
            insertion: { _ in
                steps.append("editor")
                return TextInsertion(destination: field)
            })
        await controller.prepareTestInput()
        controller.handle(.arm)
        #expect(steps == ["editor", "microphone"])
        controller.handle(.hold)
        controller.handle(.finish)
        controller.handle(.arm)
        controller.handle(.cancel)
        try await session.untilAudioEnds()
        session.output.continuation.yield(.final("first phrase"))
        try await session.untilCancelled()
        try await waitFor { field.state?.value == "first phrase" }
        #expect(field.state?.value == "first phrase")
        #expect(field.writes == 1)
    }

    @Test func confirmedNewDictationRejectsLateOldFinal() async throws {
        let oldFinal = QueuedTranscript(.final("stale"))
        let first = MemorySession()
        first.sendFinal = false
        first.queued = oldFinal
        let next = MemorySession()
        next.sendFinal = false
        let provider = StubProvider(sessions: [first, next])
        let firstField = FakeDestination()
        let nextField = FakeDestination()
        var fields = [firstField, nextField]
        let log = DiagnosticCapture()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [provider],
            panel: SilentPanel(), microphone: { StubMicrophone {} }, secureInput: { false },
            trace: log.trace, insertion: { _ in TextInsertion(destination: fields.removeFirst()) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await waitFor { first.finishCount == 1 && oldFinal.isQueued }
        controller.handle(.arm)
        controller.handle(.handsFree)
        try await waitFor { next.sendStarted }
        oldFinal.release()
        try await waitFor {
            log.entries.contains { $0.text == "provider.ignoredClosedSessionEvent" }
        }
        #expect(controller.recoverableText.isEmpty)
        #expect(firstField.writes == 0 && nextField.writes == 0)
        controller.handle(.finish)
        try await waitFor { next.finishCount == 1 }
        next.output.continuation.yield(.final("second session"))
        try await waitFor { nextField.state?.value == "second session" }
        #expect(firstField.state?.value == "")
        #expect(nextField.writes == 1)
        #expect(controller.recoverableText == "second session")
    }
}

@MainActor
final class StubProvider: TranscriptionProvider {
    let id = "soniox"
    let name: StaticString = "Fixture"
    let sampleRate = 16000.0
    var maxRecordingBytes: Int?
    var sessions: [MemorySession]
    init(sessions: [MemorySession]) { self.sessions = sessions }
    convenience init(session: MemorySession) { self.init(sessions: [session]) }
    var transcribeFile: (URL, TranscriptionOptions) async throws -> String = { _, _ in
        throw DictationError("Unexpected recorded transcription")
    }
    func transcribe(file: URL, key: String, options: TranscriptionOptions) async throws -> String {
        try await transcribeFile(file, options)
    }
    func start(
        key: String, options: TranscriptionOptions
    ) async throws -> any TranscriptionSession {
        guard !sessions.isEmpty else { throw DictationError("Unexpected session") }
        return sessions.removeFirst()
    }
}

@MainActor
final class SilentPanel: DictationPresenting {
    private(set) var content: DictationContent?
    var text: String { content?.text ?? "" }
    var isVisible = false
    func show(_ content: DictationContent) {
        self.content = content
        isVisible = true
    }
    func hide() { isVisible = false }
}
