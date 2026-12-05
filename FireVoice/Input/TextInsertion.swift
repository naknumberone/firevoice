import Foundation

@MainActor
protocol TextDestination: AnyObject {
    var supportsWriting: Bool { get }
    var supportsRange: Bool { get }
    var focusedValue: String? { get }
    func read() -> FieldState?
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool
    func paste(_ text: String, replacing original: FieldState) -> (() -> Void)?
}

@MainActor
final class TextInsertion {
    private let destination: any TextDestination
    private var range: DictatedRange
    private var pendingFrom: FieldState?
    private var closed = false

    init?(destination: any TextDestination) {
        guard let start = destination.read() else { return nil }
        self.destination = destination
        range = DictatedRange(start: start)
    }

    @discardableResult
    func preview(_ text: String) -> Bool {
        guard !closed else { return false }
        let current = destination.read()
        guard let before = current, before == range.expected else {
            if current == nil || current != pendingFrom { closed = true }
            return false
        }
        pendingFrom = nil
        guard destination.supportsWriting, destination.supportsRange,
            let edit = range.edit(field: before, text: text, final: false)
        else { return false }
        if before == edit.after { return true }
        guard destination.write(edit, from: before) else {
            closed = true
            return false
        }
        pendingFrom = before
        return true
    }

    func finish(_ text: String) async -> Bool {
        guard !closed else { return false }
        closed = true
        if let pendingFrom,
            !(await confirmed(range.expected, from: pendingFrom, final: false))
        {
            return false
        }
        guard !Task.isCancelled, let before = destination.read(), before == range.expected,
            let edit = range.edit(field: before, text: text, final: true)
        else { return false }
        if before == edit.after { return true }

        var restoreClipboard: (() -> Void)?
        if destination.supportsWriting {
            guard destination.write(edit, from: before) else { return false }
        } else {
            guard edit.range == before.range,
                let restore = destination.paste(edit.replacement, replacing: before)
            else { return false }
            restoreClipboard = restore
        }
        guard await confirmed(edit.after, from: before, final: true) else { return false }
        restoreClipboard?()
        return true
    }

    private func confirmed(_ expected: FieldState, from original: FieldState, final: Bool) async
        -> Bool
    {
        let deadline = ContinuousClock.now + .milliseconds(500)
        repeat {
            if final && expected.value != original.value {
                guard let value = destination.focusedValue else { return false }
                if value == expected.value { return true }
                guard value == original.value else { return false }
            } else {
                guard let current = destination.read() else { return false }
                if current == expected { return true }
                guard current.value == original.value || current.value == expected.value else {
                    return false
                }
            }
            guard !Task.isCancelled else { return false }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return false }
        } while ContinuousClock.now < deadline
        return false
    }
}
