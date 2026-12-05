import Foundation

@MainActor
protocol TextDestination: AnyObject {
    var supportsWriting: Bool { get }
    var supportsInlineEdits: Bool { get }
    var supportsPaste: Bool { get }
    var focusedValue: String? { get }
    func read() -> FieldState?
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool
    func paste(_ text: String, replacing original: FieldState) async -> (() -> Void)?
}

@MainActor
final class TextInsertion {
    private let trace: DictationTrace
    private let destination: any TextDestination
    private var range: DictatedRange
    private var pendingFrom: FieldState?
    private var closed = false

    init?(destination: any TextDestination, trace: DictationTrace = .standard) {
        self.trace = trace
        guard let start = destination.read() else {
            trace.record("target.initialStateUnavailable")
            return nil
        }
        trace.record("target.snapshot selection=\(start.range.length == 0 ? "caret" : "range")")
        self.destination = destination
        range = DictatedRange(start: start)
    }

    @discardableResult
    func preview(_ text: String) -> Bool {
        guard !closed else { return false }
        let current = destination.read()
        guard let before = current, before == range.expected else {
            if current == nil || current != pendingFrom {
                trace.record("preview.editorChanged")
                closed = true
            }
            return false
        }
        pendingFrom = nil
        guard destination.supportsInlineEdits,
            let edit = range.edit(field: before, text: text, final: false)
        else { return false }
        if before == edit.after { return true }
        guard destination.write(edit, from: before) else {
            trace.record("preview.writeFailed")
            closed = true
            return false
        }
        pendingFrom = before
        return true
    }

    func finish(_ text: String) async -> Bool {
        guard !closed else {
            trace.record("delivery.alreadyClosed")
            return false
        }
        closed = true
        if let pendingFrom,
            !(await confirmed(range.expected, from: pendingFrom, final: false))
        {
            trace.record("delivery.draftNotConfirmed")
            return false
        }
        guard !Task.isCancelled else {
            trace.record("delivery.cancelled")
            return false
        }
        guard let before = destination.read() else {
            trace.record("delivery.fieldUnavailable")
            return false
        }
        guard before == range.expected else {
            trace.record("delivery.editorChanged")
            return false
        }
        guard let edit = range.edit(field: before, text: text, final: true) else {
            trace.record("delivery.invalidEdit")
            return false
        }
        if before == edit.after { return true }

        return await deliver(edit, from: before)
    }

    private func deliver(_ edit: FieldEdit, from before: FieldState) async -> Bool {
        var restoreClipboard: (() -> Void)?
        if edit.range == before.range, destination.supportsPaste {
            trace.record("delivery.method=paste")
            guard let restore = await destination.paste(edit.replacement, replacing: before) else {
                return false
            }
            restoreClipboard = restore
        } else {
            guard destination.supportsWriting else {
                trace.record("delivery.noEditingCommand")
                return false
            }
            trace.record("delivery.method=axSelectedText")
            guard destination.write(edit, from: before) else {
                trace.record("delivery.writeFailed")
                return false
            }
        }
        guard await confirmed(edit.after, from: before, final: true) else {
            trace.record("delivery.notConfirmed")
            return false
        }
        restoreClipboard?()
        return true
    }

    private func confirmed(_ expected: FieldState, from original: FieldState, final: Bool) async
        -> Bool
    {
        let deadline = ContinuousClock.now + .milliseconds(500)
        let checkValueOnly = final && !expected.hasExactValue(original.value)
        repeat {
            if checkValueOnly {
                guard let value = destination.focusedValue else { return false }
                if expected.hasExactValue(value) { return true }
                guard original.hasExactValue(value) else { return false }
            } else {
                guard let current = destination.read() else { return false }
                if current == expected { return true }
                guard original.hasExactValue(current.value) || expected.hasExactValue(current.value)
                else {
                    return false
                }
            }
            guard !Task.isCancelled else { return false }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return false }
        } while ContinuousClock.now < deadline
        return false
    }
}
