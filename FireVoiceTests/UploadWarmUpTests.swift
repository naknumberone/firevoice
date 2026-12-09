import Foundation
import Testing
import os

@testable import FireVoice

/// A recorded dictation opens the upload connection while the user is still speaking.
@MainActor
struct UploadWarmUpTests {
    @Test func openAIWarmUpReachesTheUploadHostWithoutTheKey() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [URLRequest]())
        let provider = OpenAIProvider(
            http: TranscriptionHTTP { request, body in
                #expect(body == nil)
                requests.withLock { $0.append(request) }
                // A failed warm-up only means the upload opens its own connection.
                throw URLError(.notConnectedToInternet)
            })
        await provider.prepareUpload()
        let sent = requests.withLock { $0 }
        try #require(sent.count == 1)
        #expect(sent[0].url?.host == "api.openai.com")
        #expect(sent[0].httpMethod == "HEAD")
        #expect(sent[0].value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func recordedDictationKeepsTheConnectionWarmUntilTheKeyIsReleased() async throws {
        let clock = ManualClock()
        let provider = StubProvider(sessions: [])
        let attempt = try recording(with: provider, policy: .never, clock: clock)
        defer { attempt.cancel() }
        try await waitFor { provider.warmUps == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(30))
        try await waitFor { provider.warmUps == 2 && clock.sleeperCount == 1 }
        attempt.stopCapture()
        try await waitFor { clock.sleeperCount == 0 }
        #expect(provider.warmUps == 2)
    }

    @Test func releasingTheKeyLetsAStartedWarmUpFinish() async throws {
        let provider = StubProvider(sessions: [])
        let reply = AsyncStream<Void>.makeStream()
        var interrupted: Bool?
        provider.warmUp = {
            // A cancelled request would end this wait at once and drop the half-open connection.
            for await _ in reply.stream { break }
            interrupted = Task.isCancelled
        }
        let attempt = try recording(with: provider, policy: .never, clock: ManualClock())
        defer { attempt.cancel() }
        try await waitFor { provider.warmUps == 1 }
        attempt.stopCapture()
        reply.continuation.yield()
        try await waitFor { interrupted != nil }
        #expect(interrupted == false)
    }

    @Test func liveDictationOpensNoUploadConnection() async throws {
        let clock = ManualClock()
        let session = MemorySession()
        let provider = StubProvider(session: session)
        let attempt = try recording(with: provider, policy: .always, clock: clock)
        defer { attempt.cancel() }
        try await waitFor { session.sendStarted }
        #expect(provider.warmUps == 0)
        #expect(clock.sleeperCount == 0)
    }

    @Test func promotionToLiveStopsWarmingTheUploadConnection() async throws {
        let clock = ManualClock()
        let provider = StubProvider(session: MemorySession())
        let attempt = try recording(with: provider, policy: .handsFree, clock: clock)
        defer { attempt.cancel() }
        try await waitFor { provider.warmUps == 1 && clock.sleeperCount == 1 }
        attempt.handsFree = true
        try await waitFor { clock.sleeperCount == 0 }
        #expect(provider.warmUps == 1)
    }

    private func recording(
        with provider: StubProvider, policy: LivePolicy, clock: ManualClock
    ) throws -> DictationAttempt {
        let attempt = DictationAttempt(
            provider: provider, livePolicy: policy, terms: [], input: StubMicrophone {},
            trace: .standard, clock: clock.clock)
        try attempt.startCapture(key: "fixture")
        attempt.transcribe(try #require(attempt.audio), with: TranscriptionRun { _ in })
        return attempt
    }
}
