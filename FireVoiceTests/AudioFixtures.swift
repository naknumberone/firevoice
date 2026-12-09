import Foundation
import Testing

@testable import FireVoice

@MainActor
final class StubMicrophone: MicrophoneInput {
    let meter = MicrophoneMeter()
    private(set) var sampleRate: Double?
    let output = AsyncThrowingStream<Data, Error>.makeStream()
    let initialPCM: Data?
    let hearsSound: Bool
    let started: () throws -> Void
    /// `hearsSound: false` models a Bluetooth microphone that sends digital silence at first.
    init(
        initialPCM: Data? = Data([0, 0]), hearsSound: Bool = true,
        started: @escaping () throws -> Void
    ) {
        self.initialPCM = initialPCM
        self.hearsSound = hearsSound
        self.started = started
    }
    func start(sampleRate: Double) throws
        -> AsyncThrowingStream<Data, Error>
    {
        self.sampleRate = sampleRate
        try started()
        if hearsSound { meter.publish(meanSquare: 0.001) }
        if let initialPCM { output.continuation.yield(initialPCM) }
        return output.stream
    }
    func stop() { output.continuation.finish() }
}

@MainActor
final class MemorySession: TranscriptionSession {
    let output = AsyncThrowingStream<TranscriptEvent, Error>.makeStream()
    var queued: QueuedTranscript?
    var events: AsyncThrowingStream<TranscriptEvent, Error> { queued?.events ?? output.stream }
    var sent: [Data] = []
    var finishCount = 0
    var sendFinal = true
    var cancelled = false

    private(set) var sendStarted = false
    var stallSend = false
    var stallAfterFinal = false

    func send(_ pcm: Data) async throws {
        sendStarted = true
        if stallSend { try await Task.sleep(for: .seconds(60)) }
        sent.append(pcm)
    }
    func endAudio() async throws {
        finishCount += 1
        guard sendFinal else { return }
        output.continuation.yield(.final("finished"))
        output.continuation.finish()
        if stallAfterFinal { try await Task.sleep(for: .seconds(60)) }
    }
    func cancel() {
        cancelled = true
        output.continuation.finish()
    }

    func untilAudioEnds(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor(sourceLocation: sourceLocation) { finishCount > 0 }
        try #require(finishCount == 1, sourceLocation: sourceLocation)
    }

    func untilCancelled(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitFor(sourceLocation: sourceLocation) { cancelled }
    }
}

/// Holds a provider event in an in-flight read even if the caller cancels the session.
@MainActor
final class QueuedTranscript {
    private let event: TranscriptEvent
    private var resume: CheckedContinuation<Void, Never>?
    private(set) var returned = false
    var isQueued: Bool { resume != nil }

    init(_ event: TranscriptEvent) { self.event = event }

    var events: AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream(unfolding: { await self.next() })
    }

    private func next() async -> TranscriptEvent? {
        guard !returned else { return nil }
        await withCheckedContinuation { resume = $0 }
        returned = true
        return event
    }

    func release() {
        resume?.resume()
        resume = nil
    }
}
