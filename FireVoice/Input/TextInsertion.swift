import Foundation

@MainActor
protocol TextDestination: AnyObject {
    var supportsWriting: Bool { get }
    var supportsInlineEdits: Bool { get }
    var supportsPaste: Bool { get }
    var focusedValue: String? { get }
    func isSameField(as other: any TextDestination) -> Bool
    func read() -> FieldState?
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool
    func paste(_ text: String, replacing original: FieldState) async -> (() -> Void)?
}

extension TextDestination {
    func isSameField(as other: any TextDestination) -> Bool { self === other }
}

private final class FinalEdit {
    enum Outcome { case pending, confirmed, unconfirmed, notSubmitted }
    let before: FieldState
    let after: FieldState
    var outcome = Outcome.pending

    init(from before: FieldState, to after: FieldState) {
        self.before = before
        self.after = after
    }
}

@MainActor
final class TextInsertion {
    private enum Acknowledgement { case observed, unavailable, timedOut }
    private let clock: DictationClock
    private let trace: DictationTrace
    private let destination: any TextDestination
    private var range: DictatedRange
    private var pendingFrom: FieldState?
    private var finalEdit: FinalEdit?
    private var precedingEdit: FinalEdit?
    private var closed = false

    init?(
        destination: any TextDestination, trace: DictationTrace = .standard,
        clock: DictationClock = .continuous
    ) {
        self.clock = clock
        self.trace = trace
        guard let start = destination.read() else {
            trace.record("target.initialStateUnavailable")
            return nil
        }
        trace.record(start.range.length == 0 ? "target.snapshot.caret" : "target.snapshot.range")
        self.destination = destination
        range = DictatedRange(start: start)
    }

    @discardableResult
    func preview(_ text: String) -> Bool {
        guard !closed, applyPrecedingEdit() else { return false }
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
        guard await waitForPrecedingEdit() else { return false }
        if let pendingFrom,
            await acknowledgement(of: range.expected, from: pendingFrom) != .observed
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

        let delivery = FinalEdit(from: before, to: edit.after)
        finalEdit = delivery
        delivery.outcome = await deliver(edit, from: before)
        return delivery.outcome == .confirmed
    }

    @discardableResult
    func followFinalEdit(by previous: TextInsertion) -> Bool {
        guard !closed, let edit = previous.finalEdit ?? previous.precedingEdit,
            range.expected == edit.before || range.expected == edit.after,
            destination.isSameField(as: previous.destination)
        else { return false }
        precedingEdit = edit
        return applyPrecedingEdit()
    }

    private func waitForPrecedingEdit() async -> Bool {
        let deadline = clock.now() + .seconds(1)
        while precedingEdit?.outcome == .pending {
            guard !Task.isCancelled, clock.now() < deadline else { return false }
            do { try await clock.sleep(for: .milliseconds(15)) } catch { return false }
        }
        return applyPrecedingEdit()
    }

    private func applyPrecedingEdit() -> Bool {
        guard let edit = precedingEdit else { return true }
        guard edit.outcome != .pending else { return false }
        precedingEdit = nil
        if edit.outcome == .notSubmitted { return true }
        guard edit.outcome == .confirmed, destination.read() == edit.after else {
            closed = true
            return false
        }
        range = DictatedRange(start: edit.after)
        return true
    }

    private func deliver(_ edit: FieldEdit, from before: FieldState) async -> FinalEdit.Outcome {
        var restoreClipboard: (() -> Void)?
        if edit.range == before.range, destination.supportsPaste {
            trace.record("delivery.method=paste")
            guard let restore = await destination.paste(edit.replacement, replacing: before) else {
                return .notSubmitted
            }
            restoreClipboard = restore
        } else {
            guard destination.supportsWriting else {
                trace.record("delivery.noEditingCommand")
                return .notSubmitted
            }
            trace.record("delivery.method=axSelectedText")
            guard destination.write(edit, from: before) else {
                trace.record("delivery.writeFailed")
                return .unconfirmed
            }
        }
        // The editor owns the submitted command even if this recording is cancelled.
        let observation = Task {
            await acknowledgement(of: edit.after, from: before, allowValueOnly: true)
        }
        let outcome = await observation.value
        guard outcome == .observed else {
            trace.record("delivery.notConfirmed")
            if outcome == .timedOut, let restoreClipboard {
                // A stalled Paste can still read the board. Restore only after observing its edit.
                Task {
                    if await acknowledgement(
                        of: edit.after, from: before, allowValueOnly: true,
                        timeout: .seconds(3), interval: .milliseconds(100)) == .observed
                    {
                        restoreClipboard()
                    }
                }
            }
            return .unconfirmed
        }
        restoreClipboard?()
        return .confirmed
    }

    private func acknowledgement(
        of expected: FieldState, from original: FieldState, allowValueOnly: Bool = false,
        timeout: Duration = .milliseconds(500), interval: Duration = .milliseconds(15)
    ) async -> Acknowledgement {
        let deadline = clock.now() + timeout
        let checkValueOnly = allowValueOnly && !expected.hasExactValue(original.value)
        while true {
            if let result = observe(expected, from: original, valueOnly: checkValueOnly) {
                return result
            }
            guard !Task.isCancelled else { return .unavailable }
            guard clock.now() < deadline else { return .timedOut }
            do { try await clock.sleep(min(deadline, clock.now() + interval)) } catch {
                return .unavailable
            }
        }
    }

    private func observe(_ expected: FieldState, from original: FieldState, valueOnly: Bool)
        -> Acknowledgement?
    {
        if valueOnly {
            guard let value = destination.focusedValue else { return .unavailable }
            if expected.hasExactValue(value) { return .observed }
            return original.hasExactValue(value) ? nil : .unavailable
        }
        guard let current = destination.read() else { return .unavailable }
        if current == expected { return .observed }
        return original.hasExactValue(current.value) || expected.hasExactValue(current.value)
            ? nil : .unavailable
    }

}
