import Foundation
import Testing

@testable import FireVoice

/// A recorded dictation from key release to the paste and the History entry.
@MainActor
struct DictationDeliveryTests {
    @Test func transcriptIsPastedBeforeItIsSavedToHistory() async throws {
        let history = DictationHistory()
        var savedAtPaste: Int?
        let controller = try recordedController(history: history) { _ in
            savedAtPaste = history.entries.count
            return true
        }
        defer { controller.shutdown() }
        await dictate(with: controller)
        try await waitFor { history.entries.count == 1 }
        #expect(savedAtPaste == 0)
        #expect(history.entries.first?.transcript == "готово")
    }

    @Test func rejectedPasteStillSavesTheTranscript() async throws {
        let history = DictationHistory()
        let controller = try recordedController(history: history) { _ in false }
        defer { controller.shutdown() }
        await dictate(with: controller)
        try await waitFor { !controller.errors.entries.isEmpty }
        #expect(history.entries.map(\.transcript) == ["готово"])
    }

    @Test func dismissingDuringThePasteStillSavesTheTranscript() async throws {
        let history = DictationHistory()
        var dismiss: () -> Void = {}
        var pasted = false
        let controller = try recordedController(history: history) { _ in
            dismiss()
            pasted = true
            return false
        }
        defer { controller.shutdown() }
        dismiss = { controller.handle(.dismiss) }
        await dictate(with: controller)
        try await waitFor { pasted }
        try await waitFor { history.entries.count == 1 }
        #expect(history.entries.first?.transcript == "готово")
    }

    @Test func releasingTheKeyReadsTheClipboardWhileTheTranscriptIsOnItsWay() async throws {
        var steps: [String] = []
        let history = DictationHistory()
        let provider = StubProvider(sessions: [])
        let controller = try recordedController(
            history: history, provider: provider,
            insertion: TextInsertion(
                prepare: { steps.append("clipboard") },
                paste: { _ in
                    steps.append("paste")
                    return true
                }))
        defer { controller.shutdown() }
        provider.transcribeFile = { _, _ in
            steps.append("upload")
            return "готово"
        }
        await dictate(with: controller)
        try await waitFor { history.entries.count == 1 }
        #expect(steps == ["clipboard", "upload", "paste"])
    }

    @Test func traceShowsWhereTheWaitAfterReleaseWent() async throws {
        let log = DiagnosticCapture()
        let history = DictationHistory()
        let controller = try recordedController(history: history, trace: log.trace) { _ in true }
        defer { controller.shutdown() }
        await dictate(with: controller)
        try await waitFor { history.entries.count == 1 }

        let entries = log.entries
        let session = try #require(entries.first { $0.text.hasPrefix("attempt.armed ") }?.session)
        let steps = [
            "audio.stopped ms=", "upload.started bytes=48", "upload.finished ms=",
            "timing audioMs=0 releaseToTextMs=", "delivery.pasteSent"
        ]
        let positions = try steps.map { step in
            try #require(entries.firstIndex { $0.text.hasPrefix(step) }, "Missing \(step)")
        }
        #expect(positions == positions.sorted())
        #expect(positions.allSatisfy { entries[$0].session == session })

        let timing = try #require(entries.first { $0.text.hasPrefix("timing ") })
        // Only the default level is kept in the system log after the dictation.
        #expect(timing.level == .default)
        var fields: [String: String] = [:]
        for field in timing.text.split(separator: " ") {
            let pair = field.split(separator: "=")
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        let toText = try #require(fields["releaseToTextMs"].flatMap { Int($0) })
        let toPaste = try #require(fields["releaseToPasteMs"].flatMap { Int($0) })
        #expect(toText >= 0 && toPaste >= toText)
        #expect(fields["pasted"] == "true")
    }

    @Test func requestTimingIsTracedUnderTheDictationThatMadeIt() async throws {
        let log = DiagnosticCapture()
        let history = DictationHistory()
        let provider = StubProvider(sessions: [])
        let controller = try recordedController(
            history: history, trace: log.trace, provider: provider
        ) { _ in true }
        defer { controller.shutdown() }
        provider.transcribeFile = { _, _ in
            HTTPTiming.report?(
                HTTPTiming(
                    reused: true, bytes: 48, connect: (nil, nil), request: (nil, nil),
                    response: (nil, nil)))
            return "готово"
        }
        await dictate(with: controller)
        try await waitFor { history.entries.count == 1 }

        let entries = log.entries
        let session = try #require(entries.first { $0.text.hasPrefix("attempt.armed ") }?.session)
        let request = try #require(entries.first { $0.text.hasPrefix("http.metrics") })
        #expect(
            request.text
                == "http.metrics reused=true connectMs=0 sendMs=0 waitMs=0 receiveMs=0 bytes=48")
        #expect(request.session == session)
    }

    private func recordedController(
        history: DictationHistory = DictationHistory(), trace: DictationTrace = .standard,
        provider: StubProvider? = nil, paste: @escaping (String) async -> Bool
    ) throws -> DictationController {
        try recordedController(
            history: history, trace: trace, provider: provider,
            insertion: TextInsertion(paste: paste))
    }

    private func recordedController(
        history: DictationHistory = DictationHistory(), trace: DictationTrace = .standard,
        provider: StubProvider? = nil, insertion: TextInsertion
    ) throws -> DictationController {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.providerID = "soniox"
        settings.livePolicy = .never
        let provider = provider ?? StubProvider(sessions: [])
        provider.transcribeFile = { _, _ in "готово" }
        return DictationController(
            settings: settings, history: history, providers: [provider], panel: SilentPanel(),
            microphone: { StubMicrophone(initialPCM: Data([1, 0, 0, 0])) {} },
            secureInput: { false }, trace: trace, insertion: { insertion })
    }

    private func dictate(with controller: DictationController) async {
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
    }
}
