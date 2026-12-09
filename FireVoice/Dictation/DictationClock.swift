import Foundation

@MainActor
struct DictationClock {
    let now: () -> ContinuousClock.Instant
    let sleep: (ContinuousClock.Instant) async throws -> Void

    static let continuous = Self(
        now: { .now }, sleep: { try await ContinuousClock().sleep(until: $0) })

    func sleep(for duration: Duration) async throws {
        try await sleep(now() + duration)
    }
}

extension Duration {
    /// Whole milliseconds, the unit of timing diagnostics.
    var milliseconds: Int {
        Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
