import Foundation
import Testing

@testable import FireVoice

@MainActor
struct StreamRunTests {
    @Test func endingBeforeConnectDrainsAudioExactlyOnce() async throws {
        let session = MemorySession()
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var final = ""
        let run = StreamRun { update in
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
}

@MainActor
private final class MemorySession: TranscriptionSession {
    let output = AsyncThrowingStream<TranscriptEvent, Error>.makeStream()
    var events: AsyncThrowingStream<TranscriptEvent, Error> { output.stream }
    var sent: [Data] = []
    var finishCount = 0

    func send(_ pcm: Data) async throws { sent.append(pcm) }
    func endAudio() async throws {
        finishCount += 1
        output.continuation.yield(.final("finished"))
        output.continuation.finish()
    }
    func cancel() { output.continuation.finish() }
}
