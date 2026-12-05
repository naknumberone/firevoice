import Foundation
import Testing

@testable import FireVoice

@MainActor
final class StubMicrophone: MicrophoneInput {
    let meter = MicrophoneMeter()
    private(set) var sampleRate: Double?
    let output = AsyncThrowingStream<Data, Error>.makeStream()
    let started: () -> Void
    init(started: @escaping () -> Void) { self.started = started }
    func start(sampleRate: Double) throws
        -> AsyncThrowingStream<Data, Error>
    {
        self.sampleRate = sampleRate
        started()
        return output.stream
    }
    func stop() { output.continuation.finish() }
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
