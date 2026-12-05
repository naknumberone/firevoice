import Foundation

@MainActor
protocol TextDestination: AnyObject {
    var supportsWriting: Bool { get }
    func read() -> FieldState?
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool
    var supportsRange: Bool { get }
}

@MainActor
final class TextInsertion {
    private let destination: any TextDestination
    private var range: DictatedRange
    private var disabled = false

    init?(destination: any TextDestination) {
        guard let start = destination.read() else { return nil }
        self.destination = destination
        range = DictatedRange(start: start)
    }

    func apply(_ text: String, final: Bool) -> Bool {
        guard !disabled, let before = destination.read(), before == range.expected else {
            disabled = true
            return false
        }
        if final { disabled = true }
        guard destination.supportsWriting, final || destination.supportsRange else { return false }
        guard let edit = range.edit(field: before, text: text, final: final) else { return false }
        if before == edit.after { return true }
        let success = destination.write(edit, from: before)
        if !success { disabled = true }
        return success
    }
}
