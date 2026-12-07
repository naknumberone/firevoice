import Carbon.HIToolbox
import Foundation
import Testing

@testable import FireVoice

extension DictationLifecycleTests {
    @Test(arguments: [false, true])
    func escapeCancelsLiveDictationBeforeAnyWordsIncludingAPendingFinal(finishing: Bool)
        async throws
    {
        let session = MemorySession()
        let pending = QueuedTranscript(.final("late"))
        session.queued = pending
        let log = DiagnosticCapture()
        session.sendFinal = false
        let field = FakeDestination()
        let panel = SilentPanel()
        let provider = StubProvider(session: session)
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [provider],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            trace: log.trace, insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        try await waitFor { pending.isQueued }
        #expect(panel.text.isEmpty)
        if finishing {
            controller.handle(.finish)
            try await session.untilAudioEnds()
        }
        #expect(panel.isVisible)
        #expect(panel.text.isEmpty)
        try pressEscape(in: controller)
        try await session.untilCancelled()
        pending.release()
        try await waitFor {
            log.entries.contains { $0.text == "provider.ignoredClosedSessionEvent" }
        }
        #expect(controller.recoverableText.isEmpty)
        #expect(field.writes == 0 && field.pastes == 0)
        #expect(!panel.isVisible)
    }

    @Test func escapePreventsAQueuedHandsFreePreviewFromEditingTheField() async throws {
        let session = MemorySession()
        let field = FakeDestination()
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [StubProvider(session: session)],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.handsFree)
        session.output.continuation.yield(.preview("draft"))
        try await waitFor { field.state?.value == "draft" }
        session.output.continuation.yield(.preview("late correction"))
        try pressEscape(in: controller)
        try await session.untilCancelled()
        #expect(!panel.isVisible)
        #expect(field.state?.value == "draft")
        #expect(field.writes == 1)
        #expect(controller.recoverableText == "draft")
    }

    @Test(arguments: [false, true])
    func escapeCancelsRecordedDictationAndDiscardsALateReply(awaitingReply: Bool) async throws {
        let settings = try isolatedSettings()
        settings.livePolicy = .never
        let microphone = StubMicrophone {}
        let panel = SilentPanel()
        let field = FakeDestination()
        let provider = StubProvider(sessions: [])
        var reply: CheckedContinuation<String, Never>?
        var cancelledOnReturn: Bool?
        provider.transcribeFile = { _, _ in
            let text = await withCheckedContinuation { reply = $0 }
            cancelledOnReturn = Task.isCancelled
            return text
        }
        let controller = DictationController(
            settings: settings, providers: [provider], panel: panel,
            microphone: { microphone }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        microphone.output.continuation.yield(Data([1, 2, 3, 4]))
        if awaitingReply {
            controller.handle(.finish)
            try await waitFor { reply != nil }
        }
        reply?.resume(returning: "late result")
        try pressEscape(in: controller)
        if awaitingReply {
            try await waitFor { cancelledOnReturn != nil }
            #expect(cancelledOnReturn == true)
        }
        try await waitFor { !panel.isVisible }
        guard case .terminated = microphone.output.continuation.yield(Data([5, 6])) else {
            Issue.record("Microphone still accepts audio after Escape")
            return
        }
        #expect((reply != nil) == awaitingReply)
        #expect(controller.recoverableText.isEmpty)
        #expect(field.writes == 0 && field.pastes == 0)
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
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        session.output.continuation.yield(.preview("draft"))
        try await waitFor { panel.text == "draft" }
        controller.handle(.finish)
        try await session.untilAudioEnds()
        session.output.continuation.yield(.final("last word corrected"))
        try await waitFor { field.pastes == 1 }
        #expect(controller.recoverableText == "last word corrected")
        try pressEscape(in: controller)
        try await waitFor { !panel.isVisible }
        #expect(field.pastes == 1 && field.writes == 0)
        #expect(controller.recoverableText == "last word corrected")
    }

    private func pressEscape(in controller: DictationController) throws {
        let escape = try #require(
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: true))
        escape.flags = []
        try #require(controller.keyboard.consume(.keyDown, escape))
    }
}
