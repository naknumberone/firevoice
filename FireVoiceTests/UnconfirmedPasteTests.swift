import AppKit
import Testing

@testable import FireVoice

@MainActor
struct UnconfirmedPasteTests {
    @Test(arguments: [false, true])
    func aStalledPasteCannotReadTheOldClipboardOrTheNextTranscript(losesFocus: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("private original", forType: .string)
        let field = DelayedPaste(board: board)
        field.losesFocus = losesFocus
        try await field.submitUnconfirmed("late")
        if !losesFocus {
            let reads = field.observations
            field.time.advance(by: .seconds(3))
            try await waitFor { field.observations > reads && field.time.sleeperCount == 0 }
        }

        var finished = false
        let next = Task {
            let swap = await PasteboardSwap(
                "unrelated transcript", board: board, clock: field.time.clock)
            #expect(swap == nil)
            finished = true
        }
        defer { next.cancel() }
        try await waitFor { field.time.sleeperCount == 1 }
        field.time.advance(by: .milliseconds(500))
        try await waitFor { finished }
        #expect(field.consumeQueuedPaste() == "late")
        #expect(!field.cleanupRan)

        board.clearContents()
        board.setString("new copy", forType: .string)
        let newSwap = try #require(
            await PasteboardSwap("next", board: board, clock: field.time.clock))
        newSwap.restore()
        #expect(board.string(forType: .string) == "new copy")
    }

    @Test(arguments: [false, true])
    func laterAcknowledgementRestoresOnlyAnOwnedClipboard(userCopies: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("private original", forType: .string)
        let field = DelayedPaste(board: board)
        try await field.submitUnconfirmed("late")
        #expect(field.consumeQueuedPaste() == "late")
        if userCopies {
            board.clearContents()
            board.setString("new copy", forType: .string)
        }
        field.time.advance(by: .milliseconds(100))
        try await waitFor { field.cleanupRan }
        #expect(board.string(forType: .string) == (userCopies ? "new copy" : "private original"))
    }

    @Test func delayedPasteCanLeaveTheInsertedTextSelected() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("original", forType: .string)
        let field = DelayedPaste(board: board)
        field.selectsInsertedText = true
        try await field.submitUnconfirmed("late")
        #expect(field.consumeQueuedPaste() == "late")
        field.time.advance(by: .milliseconds(100))
        try await waitFor { field.cleanupRan }
        #expect(board.string(forType: .string) == "original")
    }

    @Test func overlappingTemporaryPastesRestoreTheOriginalClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("original", forType: .string)
        let time = ManualClock()
        let first = try #require(await PasteboardSwap("first", board: board, clock: time.clock))
        var acquired: PasteboardSwap?
        let next = Task {
            acquired = await PasteboardSwap("second", board: board, clock: time.clock)
        }
        defer { next.cancel() }
        try await waitFor { time.sleeperCount == 1 }
        #expect(board.string(forType: .string) == "first")
        first.restore()
        time.advance(by: .milliseconds(15))
        try await waitFor { acquired != nil }
        let second = try #require(acquired)
        #expect(board.string(forType: .string) == "second")
        second.restore()
        #expect(board.string(forType: .string) == "original")
    }
}

@MainActor
private final class DelayedPaste: TextDestination {
    let board: NSPasteboard
    let time = ManualClock()
    let supportsWriting = false
    let supportsInlineEdits = false
    let supportsPaste = true
    private var value: String? = ""
    private(set) var observations = 0
    var focusedValue: String? {
        observations += 1
        return value
    }
    var cleanupRan = false
    var losesFocus = false
    var selectsInsertedText = false

    init(board: NSPasteboard) { self.board = board }

    func submitUnconfirmed(_ text: String, sourceLocation: SourceLocation = #_sourceLocation)
        async throws
    {
        let insertion = try #require(
            TextInsertion(destination: self, clock: time.clock), sourceLocation: sourceLocation)
        var inserted: Bool?
        let submission = Task { inserted = await insertion.finish(text) }
        defer { submission.cancel() }
        if !losesFocus {
            try await waitFor(sourceLocation: sourceLocation) { time.sleeperCount == 1 }
            time.advance(by: .milliseconds(500))
        }
        try await waitFor(sourceLocation: sourceLocation) { inserted != nil }
        try #require(inserted == false, sourceLocation: sourceLocation)
        if !losesFocus {
            // The late observer has made its first read and is waiting for the editor.
            try await waitFor(sourceLocation: sourceLocation) { time.sleeperCount == 1 }
        }
    }

    func read() -> FieldState? {
        focusedValue.map {
            let count = $0.utf16.count
            let range =
                selectsInsertedText
                ? NSRange(location: 0, length: count) : NSRange(location: count, length: 0)
            return FieldState(value: $0, range: range)
        }
    }

    func write(_ edit: FieldEdit, from original: FieldState) -> Bool { false }

    func paste(_ text: String, replacing original: FieldState) async -> (() -> Void)? {
        guard let swap = await PasteboardSwap(text, board: board, clock: time.clock) else {
            return nil
        }
        if losesFocus { value = nil }
        return {
            swap.restore()
            self.cleanupRan = true
        }
    }

    func consumeQueuedPaste() -> String? {
        let text = board.string(forType: .string)
        if !losesFocus { value = text }
        return text
    }
}
