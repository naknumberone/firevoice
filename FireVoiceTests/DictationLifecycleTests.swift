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
            panel: SilentPanel(), microphone: { microphones.removeFirst() },
            insertion: { TextInsertion(destination: field) })

        controller.handle(.arm)
        #expect(openAIMicrophone.sampleRate == 24_000)
        controller.handle(handsFree ? .handsFree : .hold)
        openAIMicrophone.output.continuation.yield(Data([1, 2]))
        settings.providerID = "soniox"
        controller.handle(.finish)
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.recoverableText.isEmpty, ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(field.state?.value == "Use SwiftUI")
        #expect(field.writes == 1)

        controller.handle(.arm)
        #expect(sonioxMicrophone.sampleRate == 16_000)
        controller.handle(.hold)
        controller.handle(.finish)
        await soniox.untilCancelled()
        await controller.untilTranscript("finished")
        #expect(controller.recoverableText == "finished")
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
            panel: panel, microphone: { StubMicrophone {} },
            insertion: { TextInsertion(destination: field) })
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
            panel: panel, microphone: { StubMicrophone {} },
            insertion: { TextInsertion(destination: field) })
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
        await controller.untilTranscript("WebSocket")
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
            panel: panel, microphone: { StubMicrophone {} },
            insertion: { TextInsertion(destination: field) })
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
            panel: panel, microphone: { StubMicrophone {} }, insertion: { nil })
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        await controller.untilTranscript("finished")
        #expect(panel.isVisible)
        #expect(panel.text == "finished")
        controller.handle(.dismiss)
        #expect(!panel.isVisible)
        #expect(controller.recoverableText == "finished")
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
            microphone: { StubMicrophone { steps.append("microphone") } },
            insertion: {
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
        await controller.untilTranscript("first phrase")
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
            panel: SilentPanel(), microphone: { StubMicrophone {} },
            insertion: { TextInsertion(destination: field) })
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        await first.untilAudioEnds()
        controller.handle(.arm)
        controller.handle(.handsFree)
        first.output.continuation.yield(.final("stale"))
        controller.handle(.finish)
        await next.untilCancelled()
        await controller.untilTranscript("finished")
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
    func start(options: TranscriptionOptions) async throws -> any TranscriptionSession {
        guard !sessions.isEmpty else { throw DictationError("Unexpected session") }
        return sessions.removeFirst()
    }
}

@MainActor
private final class StubMicrophone: MicrophoneInput {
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
    func show(_ text: String) {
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

extension DictationController {
    fileprivate func untilTranscript(_ text: String) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while recoverableText != text, ContinuousClock.now < deadline { await Task.yield() }
        #expect(recoverableText == text)
    }
}
