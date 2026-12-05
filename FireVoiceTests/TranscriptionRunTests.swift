import Foundation
import Testing

@testable import FireVoice

@MainActor
struct TranscriptionRunTests {
    @Test func endingBeforeConnectDrainsAudioExactlyOnce() async throws {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var final = ""
        let run = TranscriptionRun { update in
            if case .final(let value) = update { final = value }
        }
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        audio.continuation.finish()
        run.expectFinal()
        await run.wait()
        #expect(session.sent == [Data([1, 2])])
        #expect(session.finishCount == 1)
        #expect(final == "finished")
    }
    @Test(.timeLimit(.minutes(1))) func promotionReplaysPrefixAndTailOnceWithoutSubmittingAFile()
        async
    {
        let source = PausedAudio()
        let session = MemorySession()
        let run = TranscriptionRun { _ in }
        let stream = AsyncThrowingStream<Data, Error>(unfolding: { await source.next() })
        run.start(
            audio: stream,
            input: .recorded(sampleRate: 16_000) { _ in
                Issue.record("Promoted dictation uploaded a second copy")
                return ""
            }
        ) { session }
        for await _ in source.waiting.stream { break }
        run.enableLive()
        run.enableLive()
        run.expectFinal()
        source.resume.continuation.finish()
        await run.wait()
        #expect(session.sent.reduce(Data(), +) == Data([1, 2, 3, 4]))
        #expect(session.finishCount == 1)
    }

    @Test func emptyRecordedDictationCompletesWithoutOpeningEitherAPI() async {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var final: String?
        let run = TranscriptionRun { if case .final(let text) = $0 { final = text } }
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 16_000) { _ in
                throw DictationError("Unexpected empty upload")
            }
        ) { throw DictationError("Unexpected connection") }
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(final == "")
    }

    @Test(.timeLimit(.minutes(1))) func cancellationDiscardsLateFileResponseAndRemovesRecording()
        async throws
    {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        let uploaded = AsyncStream<URL>.makeStream()
        let response = AsyncStream<Void>.makeStream()
        var updates = 0
        let run = TranscriptionRun { _ in updates += 1 }
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 24_000) { url in
                uploaded.continuation.yield(url)
                for await _ in response.stream { break }
                return "late"
            }
        ) { throw DictationError("Unexpected live connection") }
        audio.continuation.yield(Data([1, 2]))
        run.expectFinal()
        audio.continuation.finish()
        var iterator = uploaded.stream.makeAsyncIterator()
        let file = try #require(await iterator.next())
        run.cancel()
        response.continuation.finish()
        await run.wait()
        #expect(updates == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func cancelledOpeningClosesLateSession() async {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var updates = 0
        var opened: CheckedContinuation<Void, Never>?
        let run = TranscriptionRun { _ in updates += 1 }
        run.start(audio: audio.stream) {
            await withCheckedContinuation { opened = $0 }
            return session
        }
        while opened == nil { await Task.yield() }
        run.cancel()
        opened?.resume()
        await run.wait()
        #expect(session.cancelled)
        #expect(updates == 0)
    }

    @Test func connectedIdleStreamKeepsWaitingForAudio() async throws {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var final = ""
        let run = TranscriptionRun(timeout: .milliseconds(50)) {
            if case .final(let value) = $0 { final = value }
        }
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        let deadline = ContinuousClock.now + .seconds(2)
        while session.sent.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        try await Task.sleep(for: .milliseconds(160))
        #expect(!session.cancelled)
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(final == "finished")
    }

    @Test func blockedSendFailsWithoutWaitingForKeyRelease() async {
        let session = MemorySession()
        session.stallSend = true
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var errors = 0
        let run = TranscriptionRun(timeout: .milliseconds(50)) {
            if case .failure = $0 { errors += 1 }
        }
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        let deadline = ContinuousClock.now + .seconds(1)
        while errors == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(errors == 1)
        #expect(session.cancelled)
        #expect(session.finishCount == 0)
        run.cancel()
        audio.continuation.finish()
        await run.wait()
    }

    @Test func missingFinalTimesOutAndRejectsLateTranscript() async {
        let session = MemorySession()
        session.sendFinal = false
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var errors = 0
        var finals = 0
        let run = TranscriptionRun(timeout: .milliseconds(50)) { update in
            if case .failure = update { errors += 1 }
            if case .final = update { finals += 1 }
        }
        run.start(audio: audio.stream) { session }
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        session.output.continuation.yield(.final("too late"))
        #expect(errors == 1)
        #expect(finals == 0)
        #expect(session.cancelled)
    }

}

@MainActor
final class MemorySession: TranscriptionSession {
    let output = AsyncThrowingStream<TranscriptEvent, Error>.makeStream()
    var events: AsyncThrowingStream<TranscriptEvent, Error> { output.stream }
    var sent: [Data] = []
    var finishCount = 0
    var sendFinal = true
    var cancelled = false

    var stallSend = false

    func send(_ pcm: Data) async throws {
        if stallSend { try await Task.sleep(for: .seconds(60)) }
        sent.append(pcm)
    }
    func endAudio() async throws {
        finishCount += 1
        guard sendFinal else { return }
        output.continuation.yield(.final("finished"))
        output.continuation.finish()
    }
    func cancel() {
        cancelled = true
        output.continuation.finish()
    }
}

private actor PausedAudio {
    nonisolated let waiting = AsyncStream<Void>.makeStream()
    nonisolated let resume = AsyncStream<Void>.makeStream()
    private var index = 0

    func next() async -> Data? {
        index += 1
        switch index {
        case 1: return Data([1, 2])
        case 2:
            waiting.continuation.yield(())
            for await _ in resume.stream { break }
            return Data([3, 4])
        default: return nil
        }
    }
}
