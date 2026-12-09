import Foundation

/// When a recorded upload may be split, so that its earlier parts are transcribed while the
/// user is still speaking.
struct SegmentPolicy: Equatable, Sendable {
    /// Audio a part must hold before a pause may end it.
    var minimum: TimeInterval = 15
    var pause: TimeInterval = 0.5
    /// A part this long may end at a shorter pause.
    var relaxedAfter: TimeInterval = 30
    var relaxedPause: TimeInterval = 0.3
    /// Speech that must follow the pause. A click before the key is released opens no new part.
    var confirmation: TimeInterval = 1

    static let standard = SegmentPolicy()

    func endsPart(after audio: TimeInterval, pause silence: TimeInterval) -> Bool {
        if audio >= relaxedAfter { return silence >= relaxedPause }
        return audio >= minimum && silence >= pause
    }
}
