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
        session.sendFinal = false
        let field = FakeDestination()
        let panel = SilentPanel()
        let provider = StubProvider(session: session)
        let controller = DictationController(
            settings: try isolatedSettings(), providers: [provider],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        controller.handle(.arm)
        controller.handle(.hold)
        await wait { provider.sessions.isEmpty }
        #expect(panel.text.isEmpty)
        if finishing {
            controller.handle(.finish)
            await session.untilAudioEnds()
        }
        #expect(panel.isVisible)
        #expect(panel.text.isEmpty)
        try pressEscape(in: controller)
        await session.untilCancelled()
        session.output.continuation.yield(.final("late"))
        #expect(field.writes == 0)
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
        controller.handle(.arm)
        controller.handle(.handsFree)
        session.output.continuation.yield(.preview("draft"))
        await wait { field.state?.value == "draft" }
        session.output.continuation.yield(.preview("late correction"))
        try pressEscape(in: controller)
        await session.untilCancelled()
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
        controller.handle(.arm)
        controller.handle(.hold)
        microphone.output.continuation.yield(Data([1, 2, 3, 4]))
        if awaitingReply {
            controller.handle(.finish)
            await wait { reply != nil }
        }
        reply?.resume(returning: "late result")
        try pressEscape(in: controller)
        if awaitingReply {
            await wait { cancelledOnReturn != nil }
            #expect(cancelledOnReturn == true)
        }
        await wait { !panel.isVisible }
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
        try pressEscape(in: controller)
        await wait { !panel.isVisible }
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
