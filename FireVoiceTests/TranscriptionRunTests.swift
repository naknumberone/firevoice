import AVFoundation
import Testing

@testable import FireVoice

@MainActor
struct TranscriptionRunTests {
    @Test func endingBeforeConnectDrainsAudioExactlyOnce() async throws {
        let session = MemorySession()
        session.stallAfterFinal = true
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var final = ""
        let run = TranscriptionRun(
            onUnrecognized: { _, _, _ in Issue.record("Archived a successful dictation") },
            update: { if case .final(let value) = $0 { final = value } })
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        audio.continuation.finish()
        run.expectFinal()
        await run.wait()
        #expect(session.sent == [Data([1, 2])])
        #expect(session.finishCount == 1)
        #expect(final == "finished")
        #expect(run.duration == 1.0 / 16_000)
    }

    @Test func finalDuringDrainFailsBeforeAudioIsEnded() async throws {
        let session = MemorySession()
        let source = PausedAudio()
        var failed = false
        let run = TranscriptionRun {
            if case .failure = $0 { failed = true }
            if case .final = $0 { Issue.record("Accepted a transcript missing the audio tail") }
        }
        let stream = AsyncThrowingStream<Data, Error>(unfolding: { await source.next() })
        run.start(audio: stream) { session }
        try await waitFor { source.isWaiting }
        run.expectFinal()
        session.output.continuation.yield(.final("premature"))
        try await session.untilCancelled()
        source.resume.continuation.finish()
        await run.wait()
        #expect(failed)
        #expect(session.finishCount == 0)
    }

    @Test func emptyLiveAudioFinishesSilentlyWithoutEndingTheProviderStream() async {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        let session = MemorySession()
        session.sendFinal = false
        var final: String?
        let run = TranscriptionRun(
            timeout: .milliseconds(50),
            onUnrecognized: { _, _, _ in Issue.record("Archived an empty recording") },
            update: {
                if case .final(let value) = $0 { final = value }
                if case .failure(let error) = $0 { Issue.record(error) }
            })
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data())
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(final == "")
        #expect(session.finishCount == 0)
        #expect(session.sent.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func promotionReplaysPrefixAndTailOnceWithoutSubmittingAFile()
        async throws
    {
        let source = PausedAudio()
        let session = MemorySession()
        let run = TranscriptionRun(
            onRecordingLimit: { Issue.record("Stopped a promoted stream") }, update: { _ in })
        let stream = AsyncThrowingStream<Data, Error>(unfolding: { await source.next() })
        run.start(
            audio: stream,
            input: .recorded(sampleRate: 16_000, maxFileBytes: 48) { _ in
                Issue.record("Promoted dictation uploaded a second copy")
                return ""
            }
        ) { session }
        try await waitFor { source.isWaiting }
        run.enableLive()
        run.enableLive()
        run.expectFinal()
        source.resume.continuation.finish()
        await run.wait()
        #expect(session.sent.reduce(Data(), +) == Data([1, 2, 3, 4, 5, 6]))
        #expect(session.finishCount == 1)
    }

    @Test(arguments: [16_000, 24_000])
    func recordedUploadDecodesBothSecondsOfAudioAsAAC(sampleRate: Int) async throws {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var uploaded = false
        let run = TranscriptionRun { if case .failure(let error) = $0 { Issue.record(error) } }
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: Double(sampleRate)) { url in
                let file = try AVAudioFile(forReading: url)
                #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
                #expect(file.processingFormat.sampleRate == Double(sampleRate))
                #expect(file.processingFormat.channelCount == 1)
                let buffer = try #require(
                    AVAudioPCMBuffer(
                        pcmFormat: file.processingFormat, frameCapacity: UInt32(sampleRate * 2)))
                try file.read(into: buffer)
                try #require(buffer.frameLength == UInt32(sampleRate * 2))
                let channel = try #require(buffer.floatChannelData?.pointee)
                for second in 0..<2 {
                    let start = second * sampleRate + sampleRate / 4
                    #expect((start..<(start + 100)).contains { abs(channel[$0]) > 0.1 })
                }
                let bytes = try Data(contentsOf: url).count
                #expect(bytes < sampleRate * 2)
                uploaded = true
                return "recorded"
            }
        ) { throw DictationError("Unexpected live connection") }
        let samples = (0..<(sampleRate / 10)).map {
            Int16(16_000 * sin(2 * Double.pi * 440 * Double($0) / Double(sampleRate)))
        }
        let chunk = samples.withUnsafeBytes { Data($0) }
        for _ in 0..<20 { audio.continuation.yield(chunk) }
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(uploaded)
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

    @Test(arguments: [Data([3, 4]), Data([3, 4, 5, 6])])
    func uploadLimitFinishesOneFileAtTheLastWholeSample(lastChunk: Data) async {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var stops = 0
        var files: [Data] = []
        var final: String?
        let run = TranscriptionRun(
            onRecordingLimit: { stops += 1 },
            update: {
                if case .final(let value) = $0 { final = value }
                if case .failure(let error) = $0 { Issue.record(error) }
            })
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 16_000, maxFileBytes: 49) { url in
                files.append(try Data(contentsOf: url))
                return "recorded"
            }
        ) { throw DictationError("Unexpected live connection") }
        audio.continuation.yield(Data([1, 2]))
        audio.continuation.yield(lastChunk)
        audio.continuation.finish()
        await run.wait()
        #expect(stops == 1)
        #expect(files.count == 1)
        #expect(files.first?.count == 48)
        #expect(files.first?.suffix(8) == Data([4, 0, 0, 0, 1, 2, 3, 4]))
        #expect(final == "recorded")
        #expect(run.duration == 2.0 / 16_000)
    }

    @Test(.timeLimit(.minutes(1))) func cancellationDiscardsLateFileResponseAndRemovesRecording()
        async throws
    {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var uploaded: URL?
        let response = AsyncStream<Void>.makeStream()
        var updates = 0
        let run = TranscriptionRun(
            onUnrecognized: { _, _, _ in Issue.record("Archived a cancelled recording") },
            update: { _ in updates += 1 })
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 24_000) { url in
                uploaded = url
                for await _ in response.stream { break }
                return "late"
            }
        ) { throw DictationError("Unexpected live connection") }
        audio.continuation.yield(Data(repeating: 0, count: 48_000))
        run.expectFinal()
        audio.continuation.finish()
        try await waitFor { uploaded != nil }
        let file = try #require(uploaded)
        run.cancel()
        response.continuation.finish()
        await run.wait()
        #expect(updates == 0)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func cancelledOpeningClosesLateSession() async throws {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var updates = 0
        var opened: CheckedContinuation<Void, Never>?
        var returnedAfterCancellation = false
        let run = TranscriptionRun { _ in updates += 1 }
        run.start(audio: audio.stream) {
            await withCheckedContinuation { opened = $0 }
            returnedAfterCancellation = Task.isCancelled
            return session
        }
        try await waitFor { opened != nil }
        run.cancel()
        opened?.resume()
        await run.wait()
        #expect(returnedAfterCancellation)
        #expect(session.cancelled)
        #expect(updates == 0)
    }

}

extension TranscriptionRunTests {
    @Test func connectedIdleStreamKeepsWaitingForAudio() async throws {
        let clock = ManualClock()
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var final = ""
        let run = TranscriptionRun(timeout: .milliseconds(50), clock: clock.clock) {
            if case .final(let value) = $0 { final = value }
        }
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        try await waitFor { !session.sent.isEmpty && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))
        try await waitFor { clock.sleeperCount == 1 }
        #expect(!session.cancelled)
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(final == "finished")
    }

    @Test func blockedSendClosesTheProviderAndReportsFailureAfterKeyRelease() async throws {
        let clock = ManualClock()
        let session = MemorySession()
        session.stallSend = true
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var errors: [Error] = []
        let run = TranscriptionRun(timeout: .seconds(10), clock: clock.clock) {
            if case .failure(let error) = $0 { errors.append(error) }
        }
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        try await waitFor { session.sendStarted && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(11))
        try await session.untilCancelled()
        #expect(errors.isEmpty)
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(errors.count == 1)
        #expect((errors.first as? URLError)?.code == .timedOut)
        #expect(session.cancelled)
        #expect(session.finishCount == 0)
    }

    @Test func missingFinalTimesOutAndRejectsLateTranscript() async throws {
        let clock = ManualClock()
        let pending = QueuedTranscript(.final("too late"))
        let session = MemorySession()
        session.sendFinal = false
        session.queued = pending
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var errors: [Error] = []
        var finals = 0
        var saved: [Data] = []
        let run = TranscriptionRun(
            timeout: .seconds(10), clock: clock.clock,
            onUnrecognized: { url, _, _ in
                do { saved.append(try Data(contentsOf: url)) } catch { Issue.record(error) }
            },
            update: {
                if case .failure(let error) = $0 { errors.append(error) }
                if case .final = $0 { finals += 1 }
            })
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        run.expectFinal()
        audio.continuation.finish()
        try await waitFor {
            session.finishCount == 1 && pending.isQueued && clock.sleeperCount == 1
        }
        clock.advance(by: .seconds(11))
        try await waitFor { !errors.isEmpty }
        pending.release()
        await run.wait()
        #expect(pending.returned)
        #expect(errors.map(\.localizedDescription) == ["The final transcript timed out."])
        #expect(finals == 0)
        #expect(saved.map { $0.suffix(6) } == [Data([2, 0, 0, 0, 1, 2])])
        #expect(session.cancelled)
    }

}

@MainActor
private final class PausedAudio {
    var isWaiting = false
    let resume = AsyncStream<Void>.makeStream()
    private var index = 0

    func next() async -> Data? {
        index += 1
        switch index {
        case 1: return Data([1, 2])
        case 2:
            isWaiting = true
            for await _ in resume.stream { break }
            return Data([3, 4, 5, 6])
        default: return nil
        }
    }
}
