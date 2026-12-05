import Foundation
import Testing

@testable import FireVoice

@MainActor
struct DictationLifecycleTests {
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
        while panel.display.text != "web", ContinuousClock.now < deadline { await Task.yield() }
        #expect(panel.display.text == "web")
        #expect(field.state == original)
        controller.handle(.finish)
        await session.untilAudioEnds()
        session.output.continuation.yield(.final("WebSocket"))
        await session.untilCancelled()
        #expect(
            field.state
                == FieldState(value: "Use WebSocket here", range: NSRange(location: 13, length: 0)))
        #expect(field.writes == 1)
    }

    @Test func wordNavigationPreservesPendingFinal() async {
        let session = MemorySession()
        session.sendFinal = false
        let field = FakeDestination()
        let panel = SilentPanel()
        var steps: [String] = []
        let controller = DictationController(
            settings: VoiceSettings(), providers: [StubProvider(session: session)],
            panel: panel,
            microphone: { StubMicrophone { steps.append("microphone") } },
            insertion: {
                steps.append("editor")
                return TextInsertion(destination: field)
            })
        controller.handle(.arm)
        #expect(steps == ["microphone", "editor"])
        controller.handle(.hold)
        controller.handle(.finish)
        controller.handle(.arm)
        controller.handle(.cancel)
        await session.untilAudioEnds()
        session.output.continuation.yield(.final("first phrase"))
        await session.untilCancelled()
        #expect(field.state?.value == "first phrase")
        #expect(field.writes == 1)
    }

    @Test func confirmedNewDictationRejectsLateOldFinal() async {
        let first = MemorySession()
        first.sendFinal = false
        let next = MemorySession()
        let provider = StubProvider(sessions: [first, next])
        let field = FakeDestination()
        let controller = DictationController(
            settings: VoiceSettings(), providers: [provider],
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
    let output = AsyncThrowingStream<Data, Error>.makeStream()
    let started: () -> Void
    init(started: @escaping () -> Void) { self.started = started }
    func start(sampleRate: Double, level: @escaping @Sendable (Double) -> Void) throws
        -> AsyncThrowingStream<Data, Error>
    {
        started()
        return output.stream
    }
    func stop() { output.continuation.finish() }
}

@MainActor
private final class SilentPanel: DictationPresenting {
    let display = DictationDisplay()
    func show() {}
    func hide() {}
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
