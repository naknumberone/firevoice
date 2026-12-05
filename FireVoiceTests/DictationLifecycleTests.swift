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
        let openAI = OpenAIProvider(readKey: { _ in "test" }, socket: { _ in socket })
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
        await wait { controller.inputAvailable }

        controller.handle(.arm)
        #expect(openAIMicrophone.sampleRate == 24_000)
        controller.handle(handsFree ? .handsFree : .hold)
        openAIMicrophone.output.continuation.yield(Data([1, 2]))
        settings.providerID = "soniox"
        #expect(backend.state.withLock { $0.reads["soniox"] } == nil)
        #expect(controller.inputAvailable)
        controller.handle(.finish)
        await wait { field.state?.value == "Use SwiftUI" }
        #expect(field.state?.value == "Use SwiftUI")
        #expect(field.writes == 1)
        await wait {
            controller.inputAvailable && backend.state.withLock { $0.reads["soniox"] == 1 }
        }

        controller.handle(.arm)
        #expect(sonioxMicrophone.sampleRate == 16_000)
        controller.handle(.hold)
        controller.handle(.finish)
        await soniox.untilCancelled()
        await wait { controller.recoverableText == "finished" }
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
        controller.handle(.arm)
        controller.handle(.hold)
        #expect(microphone.sampleRate == nil)
        #expect(!panel.isVisible)
    }

    @Test(arguments: [true, false])
    func traceIdentifiesDeliveryOutcomeWithoutSavingPrivateText(fieldAvailable: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dictation.log")
        let log = DictationLog(url: url)
        let session = MemorySession()
        session.sendFinal = false
        let panel = SilentPanel()
        let text = "Private spoken sentence"
        let field = FakeDestination()
        field.state = FieldState(value: "Private document", range: NSRange(location: 0, length: 0))
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            trace: DictationTrace(log: log),
            insertion: { trace in
                fieldAvailable ? TextInsertion(destination: field, trace: trace) : nil
            })
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        await session.untilAudioEnds()
        session.output.continuation.yield(.final(text))
        await wait { fieldAvailable ? !panel.isVisible : panel.text == text }
        log.flush()
        let lines = try String(contentsOf: url, encoding: .utf8)
        for event in [
            "attempt.armed", "gesture.hold", "gesture.finish", "audio.stopped",
            "provider.connected", "provider.final",
            fieldAvailable ? "delivery.inserted" : "delivery.noTarget"
        ] {
            #expect(lines.contains(event))
        }
        #expect(!lines.contains(text))
        #expect(!lines.contains("Private document"))
        let sessions = lines.split(separator: "\n").compactMap {
            $0.split(separator: " ").first { $0.hasPrefix("session=") }
        }
        #expect(Set(sessions).count == 1)
    }

    @Test func localLogKeepsOnePreviousFileAndRestrictsReadAccess() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dictation.log")
        let log = DictationLog(url: url, maxBytes: 1)
        for event in ["first", "second", "third"] { log.append(event) }
        log.flush()
        #expect(try String(contentsOf: url, encoding: .utf8).hasSuffix(" third\n"))
        #expect(
            try String(contentsOf: url.appendingPathExtension("1"), encoding: .utf8).hasSuffix(
                " second\n"))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    private func isolatedSettings() throws -> VoiceSettings {
        VoiceSettings(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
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
        controller.handle(.arm)
        controller.handle(.handsFree)
        session.output.continuation.yield(.preview("new"))
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.text != "new", ContinuousClock.now < deadline { await Task.yield() }
        #expect(panel.text == "new")
        controller.handle(.cancel)
        await session.untilCancelled()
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
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let controller = DictationController(
            settings: settings, providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        controller.handle(.arm)
        controller.handle(handsFree ? .handsFree : .hold)
        session.output.continuation.yield(.preview("web"))
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.text != "web", ContinuousClock.now < deadline { await Task.yield() }
        #expect(panel.text == "web")
        #expect(field.state == original)
        controller.handle(.finish)
        await session.untilAudioEnds()
        session.output.continuation.yield(.final("WebSocket"))
        await session.untilCancelled()
        await wait { !panel.isVisible }
        #expect(!panel.isVisible)
        #expect(
            field.state
                == FieldState(value: "Use WebSocket here", range: NSRange(location: 13, length: 0)))
        #expect(field.writes == 1)
    }

    @Test(arguments: [false, true])
    func escapeCancelsVisibleDictationIncludingAPendingFinal(finishing: Bool) async throws {
        let session = MemorySession()
        session.sendFinal = false
        let field = FakeDestination()
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        controller.handle(.arm)
        controller.handle(.hold)
        if finishing {
            controller.handle(.finish)
            await session.untilAudioEnds()
        }
        #expect(panel.isVisible)
        controller.handle(.dismiss)
        #expect(!panel.isVisible)
        session.output.continuation.yield(.final("late"))
        await session.untilCancelled()
        #expect(field.writes == 0)
        #expect(!panel.isVisible)
    }

    @Test func undeliveredTranscriptStaysReadableUntilEscape() async throws {
        let session = MemorySession()
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in nil })
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        await wait { panel.text == "finished" }
        #expect(panel.isVisible)
        #expect(panel.text == "finished")
        controller.handle(.dismiss)
        #expect(!panel.isVisible)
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
            microphone: { microphone }, secureInput: { false }, insertion: { _ in nil })
        controller.handle(.arm)
        settings.livePolicy = policy == .always ? .never : .always
        controller.handle(handsFree ? .handsFree : .hold)
        microphone.output.continuation.yield(Data([1, 2, 3, 4]))
        #expect(uploads == 0)
        controller.handle(.finish)
        let live = policy == .always || (policy == .handsFree && handsFree)
        await wait { controller.recoverableText == (live ? "finished" : "recorded") }
        #expect(uploads == (live ? 0 : 1))
        #expect(provider.sessions.count == (live ? 0 : 1))
    }

    @Test func dismissDuringPasteConfirmationKeepsTheFinalTranscript() async throws {
        let session = MemorySession()
        session.sendFinal = false
        let field = FakeDestination()
        field.allowsPaste = true
        field.ignoresPaste = true
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        controller.handle(.arm)
        controller.handle(.hold)
        session.output.continuation.yield(.preview("draft"))
        await wait { panel.text == "draft" }
        controller.handle(.finish)
        await session.untilAudioEnds()
        session.output.continuation.yield(.final("last word corrected"))
        await wait { field.pastes == 1 }
        #expect(field.pastes == 1)
        #expect(controller.recoverableText == "last word corrected")
        controller.handle(.dismiss)
        #expect(controller.recoverableText == "last word corrected")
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
        controller.handle(.arm)
        #expect(steps == ["editor", "microphone"])
        controller.handle(.hold)
        controller.handle(.finish)
        controller.handle(.arm)
        controller.handle(.cancel)
        await session.untilAudioEnds()
        session.output.continuation.yield(.final("first phrase"))
        await session.untilCancelled()
        await wait { field.state?.value == "first phrase" }
        #expect(field.state?.value == "first phrase")
        #expect(field.writes == 1)
    }

    @Test func confirmedNewDictationRejectsLateOldFinal() async throws {
        let first = MemorySession()
        first.sendFinal = false
        let next = MemorySession()
        let provider = StubProvider(sessions: [first, next])
        let field = FakeDestination()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [provider],
            panel: SilentPanel(), microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        await first.untilAudioEnds()
        controller.handle(.arm)
        controller.handle(.handsFree)
        first.output.continuation.yield(.final("stale"))
        controller.handle(.finish)
        await next.untilCancelled()
        await wait { field.state?.value == "finished" }
        #expect(field.state?.value == "finished")
        #expect(field.writes == 1)
    }
}

@MainActor
private final class StubProvider: TranscriptionProvider {
    let id = "soniox"
    let name = "Fixture"
    let sampleRate = 16000.0
    var sessions: [MemorySession]
    init(sessions: [MemorySession]) { self.sessions = sessions }
    convenience init(session: MemorySession) { self.init(sessions: [session]) }
    var transcribeFile: (URL, TranscriptionOptions) async throws -> String = { _, _ in
        throw DictationError("Unexpected recorded transcription")
    }
    func transcribe(file: URL, options: TranscriptionOptions) async throws -> String {
        try await transcribeFile(file, options)
    }
    func start(options: TranscriptionOptions) async throws -> any TranscriptionSession {
        guard !sessions.isEmpty else { throw DictationError("Unexpected session") }
        return sessions.removeFirst()
    }
}

@MainActor
final class StubMicrophone: MicrophoneInput {
    private(set) var sampleRate: Double?
    let output = AsyncThrowingStream<Data, Error>.makeStream()
    let started: () -> Void
    init(started: @escaping () -> Void) { self.started = started }
    func start(sampleRate: Double) throws
        -> AsyncThrowingStream<Data, Error>
    {
        self.sampleRate = sampleRate
        started()
        return output.stream
    }
    func stop() { output.continuation.finish() }
}

@MainActor
private final class SilentPanel: DictationPresenting {
    var text = ""
    var isVisible = false
    func show(_ text: String, animatingWords: Bool) {
        self.text = text
        isVisible = true
    }
    func hide() { isVisible = false }
}

extension MemorySession {
    func untilAudioEnds() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while finishCount == 0, ContinuousClock.now < deadline { await Task.yield() }
        #expect(finishCount == 1)
    }

    func untilCancelled() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !cancelled, ContinuousClock.now < deadline { await Task.yield() }
        #expect(cancelled)
    }
}

@MainActor
private func wait(until condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition(), ContinuousClock.now < deadline { await Task.yield() }
    #expect(condition())
}
