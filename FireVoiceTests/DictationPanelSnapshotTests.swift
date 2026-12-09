import AppKit
import SnapshotTesting
import Testing

@testable import FireVoice

@MainActor
struct DictationPanelSnapshotTests {
    @Test func recordedDictation() async throws {
        let panel = SnapshotPanel()
        let controller = try await makeController(
            policy: .never, panel: panel, session: MemorySession())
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
        let controller = try await makeController(policy: .always, panel: panel, session: session)
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        try #require(panel.isVisible)
        guard case .recording = panel.content else {
            Issue.record("Live dictation must start with the recording indicator")
            return
        }
        session.output.continuation.yield(.preview("Проверим"))
        try await panel.waitForText("Проверим")
        assertSnapshot(of: panel.surface, as: .image, named: "firstWord")
        session.output.continuation.yield(.preview("Проверим запись"))
        try await panel.waitForText("Проверим запись")
        assertSnapshot(of: panel.surface, as: .image, named: "words")
        controller.handle(.finish)
        try #require(panel.isVisible)
        #expect(panel.text == "Проверим запись")
    }

    @Test func blankPreviewHidesThePanelUntilSpeechResumes() async throws {
        let session = MemorySession()
        let panel = SnapshotPanel()
        let controller = try await makeController(policy: .always, panel: panel, session: session)
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        session.output.continuation.yield(.preview("Начало"))
        try await panel.waitForText("Начало")
        session.output.continuation.yield(.preview(" "))
        try await waitFor { !panel.isVisible }
        session.output.continuation.yield(.preview("Продолжение"))
        try await panel.waitForText("Продолжение")
    }

    @Test(arguments: [false, true])
    func dictationError(afterWords: Bool) async throws {
        let session = MemorySession()
        let panel = SnapshotPanel()
        let controller = try await makeController(policy: .always, panel: panel, session: session)
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        let draft = "Первые слова"
        if afterWords {
            session.output.continuation.yield(.preview(draft))
            try await panel.waitForText(draft)
        }
        session.output.continuation.finish(throwing: DictationError("Connection lost."))
        try await session.untilCancelled()
        controller.handle(.finish)
        try await waitFor {
            if case .error = panel.content { return true }
            return false
        }
        try #require(panel.isVisible)
        #expect(panel.text.isEmpty)
        guard case .error(let label) = panel.content else {
            Issue.record("The panel must show the dictation error")
            return
        }
        #expect(label == "Connection lost.")
        if afterWords { assertSnapshot(of: panel.surface, as: .image, named: "afterWords") }
    }

    @Test func errorDismissesItselfAndLeavesANewerTranscriptVisible() async throws {
        let timer = ManualClock()
        let replaced = DictationPanel(clock: timer.clock)
        let expired = DictationPanel(clock: timer.clock)
        defer {
            replaced.hide()
            expired.hide()
        }
        replaced.show(.error(accessibilityLabel: "Connection lost."))
        expired.show(.error(accessibilityLabel: "Connection lost."))
        try #require(expired.isVisible && replaced.isVisible)
        try await waitFor { timer.sleeperCount == 2 }
        replaced.show(.livePreview("Новая диктовка"))
        timer.advance(by: .seconds(2))
        try await waitFor { !expired.isVisible }
        #expect(replaced.isVisible)
    }

    @Test func switchingToHandsFreeKeepsTheIndicatorUntilSpeech() async throws {
        let panel = SnapshotPanel()
        let controller = try await makeController(
            policy: .handsFree, panel: panel, session: MemorySession())
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        #expect(panel.isVisible)
        controller.handle(.handsFree)
        #expect(panel.isVisible && panel.text.isEmpty)
    }

    @Test func panelAppearsOnlyOnceTheMicrophoneDeliversSound() async throws {
        let panel = SnapshotPanel()
        let microphone = StubMicrophone(hearsSound: false) {}
        let controller = try await makeController(
            policy: .never, panel: panel, session: MemorySession(), microphone: { microphone })
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        #expect(!panel.isVisible, "A silent microphone must keep the panel hidden")
        // AirPods deliver exact zeros while their Bluetooth link switches to headset mode.
        microphone.meter.publish(meanSquare: 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!panel.isVisible, "Digital silence must not reveal the panel")
        microphone.meter.publish(meanSquare: 0.000_001)
        try await waitFor {
            if panel.isVisible, case .recording = panel.content { true } else { false }
        }
    }

    @Test func releaseBeforeSoundKeepsThePanelHidden() async throws {
        let panel = SnapshotPanel()
        let controller = try await makeController(
            policy: .never, panel: panel, session: MemorySession(),
            microphone: { StubMicrophone(hearsSound: false) {} })
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        #expect(!panel.isVisible)
    }

    @Test func lateSoundFromAFinishingDictationLeavesTheNextIndicatorAlone() async throws {
        let panel = SnapshotPanel()
        let provider = StubProvider(session: MemorySession())
        provider.transcribeFile = { _, _ in
            try await Task.sleep(for: .seconds(60))
            return ""
        }
        let late = StubMicrophone(hearsSound: false) {}
        var microphones = [late, StubMicrophone {}]
        let controller = try await makeController(
            policy: .never, panel: panel, session: MemorySession(), provider: provider,
            microphone: { microphones.removeFirst() })
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        controller.handle(.arm)
        controller.handle(.hold)
        guard case .recording = panel.content else {
            Issue.record("The next dictation must show its own recording indicator")
            return
        }
        late.meter.publish(meanSquare: 0.001)
        try await Task.sleep(for: .milliseconds(50))
        guard case .recording = panel.content else {
            Issue.record("Late sound from the previous dictation must not take over the panel")
            return
        }
    }

    private func makeController(
        policy: LivePolicy, panel: SnapshotPanel, session: MemorySession,
        provider: StubProvider? = nil,
        microphone: @escaping () -> StubMicrophone = { StubMicrophone {} }
    ) async throws -> DictationController {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.providerID = "soniox"
        settings.livePolicy = policy
        let controller = DictationController(
            settings: settings, providers: [provider ?? StubProvider(session: session)],
            panel: panel, microphone: { microphone() }, secureInput: { false },
            insertion: { PasteSpy().insertion })
        await controller.prepareTestInput()
        return controller
    }
}

/// Render the production AppKit surface offscreen at the settled frame of its animation.
@MainActor
private final class SnapshotPanel: DictationPresenting {
    let surface = TranscriptSurface(frame: .zero)
    let window = NSWindow(
        contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
    var isVisible = false
    private(set) var content: DictationContent?
    var text: String { content?.text ?? "" }

    init() {
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = surface
    }

    func show(_ content: DictationContent) {
        window.setContentSize(surface.update(content, limit: 360, reduceMotion: true))
        surface.layoutSubtreeIfNeeded()
        self.content = content
        isVisible = true
    }

    func waitForText(_ expected: String) async throws {
        try await waitFor { self.isVisible && self.text == expected }
    }

    func hide() {
        surface.clear()
        content = nil
        isVisible = false
    }
}
