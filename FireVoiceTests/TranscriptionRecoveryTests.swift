import Foundation
import Testing

@testable import FireVoice

@MainActor
struct TranscriptionRecoveryTests {
    @Test func savedFileReplayStreamsOriginalPCMAndReturnsTheFinal() async throws {
        let recording = try WaveRecording(sampleRate: 24_000)
        defer { withExtendedLifetime(recording) {} }
        let pcm = Data(repeating: 0xFE, count: 100_000)
        try await recording.append(pcm)
        _ = try await recording.finish()
        let session = MemorySession()
        let text = try await TranscriptionRun.retranscribe(file: recording.url) { session }
        #expect(text == "finished")
        #expect(session.sent.count > 1)
        #expect(session.sent.reduce(Data(), +) == pcm)
        #expect(session.cancelled)
        #expect(FileManager.default.fileExists(atPath: recording.url.path))
    }

    @Test func cancellingSavedFileReplayStopsTheProviderWithoutRemovingTheFile() async throws {
        let recording = try WaveRecording(sampleRate: 24_000)
        defer { withExtendedLifetime(recording) {} }
        try await recording.append(Data([1, 2]))
        _ = try await recording.finish()
        let session = MemorySession()
        session.stallSend = true
        let replay = Task {
            try await TranscriptionRun.retranscribe(file: recording.url) { session }
        }
        try await waitFor { session.sendStarted }
        replay.cancel()
        await #expect(throws: CancellationError.self) { try await replay.value }
        #expect(session.cancelled)
        #expect(FileManager.default.fileExists(atPath: recording.url.path))
    }

    @Test(arguments: [false, true])
    func liveFailurePreservesAudioThroughRelease(promoted: Bool) async throws {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(0))
        func sendWhenRequested(_ data: Data) async throws {
            var accepted = false
            try await waitFor {
                if !accepted, case .enqueued = audio.continuation.yield(data) { accepted = true }
                return accepted
            }
        }
        var files: [Data] = []
        var failures = 0
        let run = TranscriptionRun(
            onUnrecognized: { url, duration, error in
                do { files.append(try Data(contentsOf: url)) } catch { Issue.record(error) }
                #expect(duration == 3.0 / 24_000)
                #expect((error as? URLError)?.code == .networkConnectionLost)
            },
            update: {
                if case .failure = $0 {
                    #expect(files.count == 1)
                    failures += 1
                }
            })
        let input: TranscriptionRun.Input =
            promoted
            ? .recorded(sampleRate: 24_000) { _ in throw DictationError("Unexpected upload") }
            : .live(sampleRate: 24_000)
        run.start(audio: audio.stream, input: input) { session }
        try await sendWhenRequested(Data([1, 2]))
        // Requesting the next chunk means the writer has already appended the prefix.
        try await sendWhenRequested(Data())
        if promoted { run.enableLive() }
        try await sendWhenRequested(Data([3, 4]))
        try await waitFor { session.sent.reduce(Data(), +).count == 4 }
        session.output.continuation.finish(throwing: URLError(.networkConnectionLost))
        try await session.untilCancelled()
        #expect(files.isEmpty && failures == 0)
        try await sendWhenRequested(Data([5, 6]))
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        let wave = try #require(files.first)
        #expect(wave.prefix(4) == Data("RIFF".utf8))
        #expect(wave.suffix(10) == Data([6, 0, 0, 0, 1, 2, 3, 4, 5, 6]))
        #expect(failures == 1)
    }

    @Test(arguments: [false, true])
    func connectionFailureBeforeFirstSampleKeepsOnlyFinishedAudio(cancel: Bool) async throws {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var connecting = false
        var recordings: [Data] = []
        let run = TranscriptionRun(
            onUnrecognized: { url, _, _ in
                do { recordings.append(try Data(contentsOf: url)) } catch { Issue.record(error) }
            }, update: { _ in })
        run.start(audio: audio.stream) {
            connecting = true
            throw URLError(.notConnectedToInternet)
        }
        try await waitFor { connecting }
        audio.continuation.yield(Data([0, 0]))
        if cancel { run.cancel() } else { run.expectFinal() }
        audio.continuation.finish()
        await run.wait()
        #expect(recordings.count == (cancel ? 0 : 1))
        if !cancel {
            #expect(recordings.first?.suffix(6) == Data([2, 0, 0, 0, 0, 0]))
        }
    }

    @Test(arguments: [false, true])
    func recordedFailureAndBlankTranscriptPreserveTheFinalizedFile(blank: Bool) async throws {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        let pcm = Data(repeating: 0x31, count: 32_000)
        var files: [Data] = []
        var failures = 0
        let run = TranscriptionRun(
            onUnrecognized: { url, duration, _ in
                do { files.append(try Data(contentsOf: url)) } catch { Issue.record(error) }
                #expect(duration == 1)
            },
            update: { if case .failure = $0 { failures += 1 } })
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 16_000) { upload in
                #expect(upload.pathExtension == "m4a")
                if blank { return " \n" }
                throw URLError(.cannotConnectToHost)
            }
        ) { throw DictationError("Unexpected connection") }
        audio.continuation.yield(pcm)
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(files.map { $0.dropFirst(44) } == [pcm])
        #expect(failures == 1)
    }

    @Test(arguments: [false, true])
    func captureFailureRetainsSamplesCapturedBeforeTheError(invalidPCM: Bool) async throws {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var saved: Data?
        var source: String?
        let run = TranscriptionRun(
            onUnrecognized: { url, _, _ in
                do { saved = try Data(contentsOf: url) } catch { Issue.record(error) }
            },
            update: {
                if case .failure(let error) = $0 {
                    source = (error as? SourcedFailure)?.source.description
                }
            })
        run.start(audio: audio.stream) { session }
        audio.continuation.yield(Data([1, 2]))
        if invalidPCM {
            audio.continuation.yield(Data([3]))
            audio.continuation.finish()
        } else {
            audio.continuation.finish(
                throwing: SourcedFailure("Microphone", CocoaError(.fileReadCorruptFile)))
        }
        await run.wait()
        #expect(saved?.suffix(6) == Data([2, 0, 0, 0, 1, 2]))
        #expect(source == (invalidPCM ? "Audio recording" : "Microphone"))
        #expect(session.finishCount == 0)
    }
}
