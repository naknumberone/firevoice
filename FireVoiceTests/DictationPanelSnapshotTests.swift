import AppKit
import SnapshotTesting
import Testing

@testable import FireVoice

@MainActor
struct DictationPanelSnapshotTests {
    @Test func recordedDictation() throws {
        let panel = SnapshotPanel()
        let controller = try makeController(policy: .never, panel: panel, session: MemorySession())
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        try #require(panel.isVisible)
        assertSnapshot(of: panel.surface, as: .image, named: "recording")
        controller.handle(.finish)
        try #require(panel.isVisible)
        assertSnapshot(of: panel.surface, as: .image, named: "processing")
    }

    @Test func liveDictation() async throws {
        let panel = SnapshotPanel()
        let session = MemorySession()
        session.sendFinal = false
        let controller = try makeController(policy: .always, panel: panel, session: session)
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        try #require(panel.isVisible)
        assertSnapshot(of: panel.surface, as: .image, named: "listening")
        session.output.continuation.yield(.preview("Проверим"))
        try await panel.waitForText("Проверим")
        assertSnapshot(of: panel.surface, as: .image, named: "firstWord")
        session.output.continuation.yield(.preview(" "))
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.isVisible, ContinuousClock.now < deadline { await Task.yield() }
        #expect(!panel.isVisible)
        session.output.continuation.yield(.preview("Проверим запись"))
        try await panel.waitForText("Проверим запись")
        assertSnapshot(of: panel.surface, as: .image, named: "words")
        controller.handle(.finish)
        try #require(panel.isVisible)
        assertSnapshot(of: panel.surface, as: .image, named: "awaitingFinal")
    }

    @Test(arguments: [false, true])
    func dictationError(afterWords: Bool) async throws {
        let session = MemorySession()
        let panel = SnapshotPanel()
        let controller = try makeController(policy: .always, panel: panel, session: session)
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        let draft = "Первые слова"
        if afterWords {
            session.output.continuation.yield(.preview(draft))
            try await panel.waitForText(draft)
        }
        session.output.continuation.finish(throwing: DictationError("Connection lost."))
        await session.untilCancelled()
        try #require(panel.isVisible)
        #expect(panel.text.isEmpty)
        #expect(controller.recoverableText == (afterWords ? draft : ""))
        assertSnapshot(
            of: panel.surface, as: .image, named: afterWords ? "afterWords" : "beforeWords")
    }

    @Test func errorDismissesItselfAndLeavesANewerTranscriptVisible() async throws {
        let replaced = DictationPanel()
        let expired = DictationPanel()
        defer {
            replaced.hide()
            expired.hide()
        }
        replaced.show(.error(accessibilityLabel: "Connection lost."))
        replaced.show(.livePreview("Новая диктовка"))
        expired.show(.error(accessibilityLabel: "Connection lost."))
        try #require(expired.isVisible && replaced.isVisible)
        let deadline = ContinuousClock.now + .seconds(4)
        while expired.isVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!expired.isVisible)
        #expect(replaced.isVisible)
    }

    @Test func switchingToHandsFreeKeepsTheIndicatorUntilSpeech() throws {
        let panel = SnapshotPanel()
        let controller = try makeController(
            policy: .handsFree, panel: panel, session: MemorySession())
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        #expect(panel.isVisible)
        controller.handle(.handsFree)
        #expect(panel.isVisible && panel.text.isEmpty)
    }

    private func makeController(
        policy: LivePolicy, panel: SnapshotPanel, session: MemorySession
    ) throws -> DictationController {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.providerID = "soniox"
        settings.livePolicy = policy
        return DictationController(
            settings: settings, providers: [StubProvider(session: session)], panel: panel,
            microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: FakeDestination()) })
    }
}

/// Render the production AppKit surface offscreen at the settled frame of its animation.
@MainActor
private final class SnapshotPanel: DictationPresenting {
    let surface = TranscriptSurface(frame: .zero)
    let window = NSWindow(
        contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
    var isVisible = false
    var text = ""

    init() {
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = surface
    }

    func show(_ content: DictationContent) {
        window.setContentSize(surface.update(content, limit: 360, reduceMotion: true))
        surface.layoutSubtreeIfNeeded()
        text = content.text
        isVisible = true
    }

    func waitForText(_ expected: String) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while text != expected, ContinuousClock.now < deadline { await Task.yield() }
        try #require(isVisible && text == expected)
    }

    func hide() {
        surface.clear()
        text = ""
        isVisible = false
    }
}
