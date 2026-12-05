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
        #expect(!panel.isVisible)
        let phrase = "Проверим запись"
        session.output.continuation.yield(.preview(phrase))
        let deadline = ContinuousClock.now + .seconds(2)
        while panel.text != phrase, ContinuousClock.now < deadline { await Task.yield() }
        try #require(panel.isVisible && panel.text == phrase)
        assertSnapshot(of: panel.surface, as: .image, named: "words")
        controller.handle(.finish)
        try #require(panel.isVisible && panel.text == phrase)
        assertSnapshot(of: panel.surface, as: .image, named: "words")
    }

    @Test func switchingToHandsFreeRemovesTheRecordedIndicatorImmediately() throws {
        let panel = SnapshotPanel()
        let controller = try makeController(
            policy: .handsFree, panel: panel, session: MemorySession())
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        #expect(panel.isVisible)
        controller.handle(.handsFree)
        #expect(!panel.isVisible)
    }

    private func makeController(policy: LivePolicy, panel: SnapshotPanel, session: MemorySession)
        throws -> DictationController
    {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.livePolicy = policy
        return DictationController(
            settings: settings, providers: [StubProvider(session: session)], panel: panel,
            microphone: { StubMicrophone {} }, secureInput: { false }, insertion: { _ in nil })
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

    func hide() {
        surface.clear()
        text = ""
        isVisible = false
    }
}
