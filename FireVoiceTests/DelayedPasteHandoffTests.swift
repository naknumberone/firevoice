import AppKit
import Testing

@testable import FireVoice

@MainActor
struct DelayedPasteHandoffTests {
    enum Timing: CaseIterable { case beforeFinal, afterFinal, afterDismiss, never }

    @Test(arguments: Timing.allCases)
    func theNextRecordingWaitsForThePreviousPaste(_ timing: Timing) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("clipboard", forType: .string)
        let field = QueuedPasteField(board: board)
        let first = MemorySession()
        first.sendFinal = false
        let second = MemorySession()
        let panel = SilentPanel()
        let controller = DictationController(
            settings: try DictationLifecycleTests().isolatedSettings(),
            providers: [StubProvider(sessions: [first, second])], panel: panel,
            microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await first.untilAudioEnds()
        controller.handle(.arm)
        first.output.continuation.yield(.final("first "))
        try await waitFor { field.firstPaste != nil }
        controller.handle(.handsFree)
        second.output.continuation.yield(.preview("draft"))
        try await waitFor { panel.text == "draft" }
        #expect(field.state.value == "")
        if timing == .beforeFinal {
            field.firstPaste?()
            try await waitFor { field.state.value == "first draft" }
        }
        controller.handle(.finish)
        try await waitFor { controller.recoverableText == "finished" }
        if timing == .afterDismiss { controller.handle(.dismiss) }
        if timing == .afterFinal || timing == .afterDismiss { field.firstPaste?() }
        try await waitFor {
            !panel.isVisible
                && board.string(forType: .string) == (timing == .never ? "first " : "clipboard")
        }
        switch timing {
        case .beforeFinal, .afterFinal: #expect(field.state.value == "first finished")
        case .afterDismiss: #expect(field.state.value == "first ")
        case .never: #expect(field.state.value.isEmpty)
        }
    }
}

@MainActor
private final class QueuedPasteField: TextDestination {
    let board: NSPasteboard
    let supportsWriting = true
    let supportsInlineEdits = true
    let supportsPaste = true
    var state = FieldState(value: "", range: NSRange(location: 0, length: 0))
    var focusedValue: String? { state.value }
    var firstPaste: (() -> Void)?

    init(board: NSPasteboard) { self.board = board }
    func read() -> FieldState? { state }
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool {
        guard state == original else { return false }
        state = edit.after
        return true
    }

    func paste(_ text: String, replacing original: FieldState) async -> (() -> Void)? {
        guard
            let swap = await PasteboardSwap(
                text, board: board, canReplace: { self.state == original })
        else { return nil }
        let apply = { [weak self] in
            guard let self, let contents = board.string(forType: .string) else { return }
            let value = (state.value as NSString).replacingCharacters(
                in: state.range, with: contents)
            state = FieldState(
                value: value,
                range: NSRange(location: state.range.location + contents.utf16.count, length: 0))
        }
        if firstPaste == nil { firstPaste = apply } else { apply() }
        return swap.restore
    }
}
