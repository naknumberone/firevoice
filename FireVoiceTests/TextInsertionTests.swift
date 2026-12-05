import AppKit
import Testing

@testable import FireVoice

@MainActor
struct TextInsertionTests {
    @Test(arguments: ["", "  \n"])
    func silentDictationPreservesSelectedCode(_ transcript: String) async throws {
        let field = FakeDestination()
        let original = FieldState(value: "old()", range: NSRange(location: 0, length: 5))
        field.state = original
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!(await insertion.finish(transcript)))
        #expect(field.state == original)
        #expect(field.writes == 0)
    }

    @Test func changedSelectionHasADistinctFailureInTheLog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("dictation.log")
        let log = DictationLog(url: url)
        let field = FakeDestination()
        let insertion = try #require(
            TextInsertion(destination: field, trace: DictationTrace(log: log)))
        field.state = FieldState(value: "manual edit", range: NSRange(location: 1, length: 0))
        #expect(!(await insertion.finish("sensitive transcript")))
        log.flush()
        let lines = try String(contentsOf: url, encoding: .utf8)
        #expect(lines.contains("delivery.editorChanged"))
        #expect(!lines.contains("manual edit"))
        #expect(!lines.contains("sensitive transcript"))
    }

    @Test func changedSelectionSurvivesPendingFinal() async throws {
        let field = FakeDestination()
        field.state = FieldState(value: "one two", range: NSRange(location: 0, length: 3))
        let insertion = try #require(TextInsertion(destination: field))
        let changed = FieldState(value: "one two", range: NSRange(location: 4, length: 3))
        field.state = changed
        #expect(!(await insertion.finish("three")))
        #expect(field.state == changed)
        #expect(field.writes == 0)
    }

    @Test func ambiguousWriteIsNeverRetried() async throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        field.writeResult = false
        #expect(!insertion.preview("draft"))
        #expect(!(await insertion.finish("final")))
        #expect(field.writes == 1)
    }

    @Test func fallbackWaitsForFinalAndRechecksFocus() async throws {
        let field = FakeDestination()
        field.supportsWriting = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.preview("draft"))
        field.allowsPaste = true
        field.state = nil
        #expect(!(await insertion.finish("final")))
        #expect(field.pastes == 0)
        #expect(field.writes == 0)
    }

    @Test func fieldWithoutWritableRangeGetsOnlyFinal() async throws {
        let field = FakeDestination()
        field.supportsRange = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.preview("draft"))
        #expect(field.state?.value == "")
        #expect(await insertion.finish("final"))
        #expect(field.state?.value == "final")
    }

    @Test func unavailableDirectWriteLeavesBusyEditorAndClipboardUntouched() async throws {
        let field = FakeDestination()
        field.supportsWriting = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!(await insertion.finish("final")))
        #expect(field.state?.value == "")
        #expect(field.writes == 0)
    }

    @Test func finalPastesOverOnlyTheOriginalSelectionAndRestoresClipboard() async throws {
        let field = FakeDestination()
        field.state = FieldState(value: "Use 🧪 here", range: NSRange(location: 4, length: 2))
        field.supportsWriting = false
        field.allowsPaste = true
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.preview("draft"))
        #expect(await insertion.finish("Swift"))
        #expect(field.state?.value == "Use Swift here")
        #expect(field.pastes == 1)
        #expect(field.restores == 1)
        #expect(!(await insertion.finish("duplicate")))
    }

    @Test func finalDeliveryCanBeConfirmedWhenEditorStopsReportingTheCaret() async throws {
        let field = FakeDestination()
        field.supportsWriting = false
        field.allowsPaste = true
        field.losesCaretAfterPaste = true
        let insertion = try #require(TextInsertion(destination: field))
        #expect(await insertion.finish("exactly once"))
        #expect(field.state?.value == "exactly once")
        #expect(field.restores == 1)
    }

    @Test func delayedEditorAcknowledgmentDoesNotDuplicateTextOrLoseTheFinal() async throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        field.delayed = true
        _ = insertion.preview("Fire")
        #expect(await insertion.finish("Fire Voice"))
        #expect(field.state?.value == "Fire Voice")
        #expect(field.writes == 2)
        #expect(field.pastes == 0)
    }

    @Test func pasteWorksWithAnEmptyClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        let swap = try #require(PasteboardSwap("first", board: board))
        #expect(board.string(forType: .string) == "first")
        swap.restore()
        #expect(board.string(forType: .string) == nil)
    }

    @Test(arguments: [true, false])
    func clipboardRestorationRespectsNewCopies(changed: Bool) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        item.setData(Data([7, 8]), forType: .rtf)
        board.clearContents()
        #expect(board.writeObjects([item]))
        #expect(board.string(forType: .string) == "original")
        let swap = try #require(PasteboardSwap("dictated", board: board))
        #expect(board.string(forType: .string) == "dictated")
        if changed {
            board.clearContents()
            board.setString("new copy", forType: .string)
        }
        swap.restore()
        #expect(board.string(forType: .string) == (changed ? "new copy" : "original"))
        if !changed { #expect(board.data(forType: .rtf) == Data([7, 8])) }
    }

    @Test func finalReplacesEarlierDraftOnlyOnce() async throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.preview("Fire"))
        #expect(await insertion.finish("Fire Voice"))
        #expect(field.state?.value == "Fire Voice")
        #expect(field.writes == 2)
    }

    @Test func unchangedFinalClosesTheInsertion() async throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.preview("term"))
        #expect(await insertion.finish("term"))
        #expect(!(await insertion.finish("late correction")))
        #expect(field.state?.value == "term")
        #expect(field.writes == 1)
    }

    @Test func returningToFieldAfterObservedFocusLossDoesNotResumeWrites() async throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.preview("draft"))
        let prior = field.state
        field.state = nil
        #expect(!insertion.preview("longer draft"))
        field.state = prior
        #expect(!(await insertion.finish("final")))
        #expect(field.writes == 1)
    }
}

@MainActor
final class FakeDestination: TextDestination {
    var state: FieldState? = FieldState(value: "", range: NSRange(location: 0, length: 0))
    var supportsWriting = true
    var supportsRange = true
    var writeResult = true
    var writes = 0
    var pastes = 0
    var restores = 0
    var losesCaretAfterPaste = false
    var allowsPaste = false
    var delayed = false

    func paste(_ text: String, replacing original: FieldState) -> (() -> Void)? {
        guard allowsPaste, state == original else { return nil }
        pastes += 1
        let result = (original.value as NSString).replacingCharacters(
            in: original.range, with: text)
        state = FieldState(
            value: result,
            range: NSRange(location: original.range.location + text.utf16.count, length: 0))
        return { self.restores += 1 }
    }

    var focusedValue: String? { state?.value }
    func read() -> FieldState? { losesCaretAfterPaste && pastes > 0 ? nil : state }
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool {
        writes += 1
        guard writeResult else { return false }
        if delayed {
            Task {
                await Task.yield()
                state = edit.after
            }
        } else {
            state = edit.after
        }
        return true
    }
}
