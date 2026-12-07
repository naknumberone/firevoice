import Foundation
import Testing

@testable import FireVoice

@MainActor
final class ManualClock {
    private var now = ContinuousClock.now
    private var sleepers: [UUID: (ContinuousClock.Instant, AsyncStream<Void>.Continuation)] = [:]
    var sleeperCount: Int { sleepers.count }
    var clock: DictationClock { DictationClock(now: { self.now }, sleep: sleep) }

    private func sleep(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        guard now < deadline else { return }
        let id = UUID()
        let signal = AsyncStream<Void>.makeStream()
        sleepers[id] = (deadline, signal.continuation)
        for await _ in signal.stream {}
        sleepers[id] = nil
        try Task.checkCancellation()
    }

    func advance(by duration: Duration) {
        precondition(duration >= .zero)
        now += duration
        for (id, (deadline, signal)) in sleepers where deadline <= now {
            sleepers.removeValue(forKey: id)
            signal.finish()
        }
    }
}

@MainActor
func waitFor(
    sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
    }
    try #require(condition(), "Timed out waiting for the fixture", sourceLocation: sourceLocation)
}
