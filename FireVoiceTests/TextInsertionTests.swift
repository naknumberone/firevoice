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

    @Test func equivalentUnicodeWithDifferentOffsetsInvalidatesTheSelection() async throws {
        let field = FakeDestination()
        let selection = NSRange(location: 2, length: 1)
        field.state = FieldState(value: "\u{e9}ab", range: selection)
        let insertion = try #require(TextInsertion(destination: field))
        field.state = FieldState(value: "e\u{301}ab", range: selection)
        #expect(!(await insertion.finish("replacement")))
        #expect(field.writes == 0)
    }

    @Test func deliveryRequiresTheExactUTF16Value() async throws {
        let field = FakeDestination()
        field.state = FieldState(value: "x", range: NSRange(location: 0, length: 1))
        field.allowsPaste = true
        field.resultOfPaste = "e\u{301}"
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!(await insertion.finish("\u{e9}")))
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

    @Test(
        .serialized, arguments: [NSRange(location: 2, length: 0), NSRange(location: 2, length: 3)])
    func nativePasteDeliversDespiteAnIneffectiveAXSetter(selection: NSRange) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("original clipboard", forType: .string)
        let field = PasteEditor(board: board)
        let previousMenu = NSApp.mainMenu
        NSApp.mainMenu = field.menu()
        defer { NSApp.mainMenu = previousMenu }
        #expect(field.supportsPaste)
        field.editor.string = "a old!"
        field.editor.setSelectedRange(selection)
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.preview("draft"))
        #expect(await insertion.finish("Swift"))
        #expect(field.editor.string == (selection.length == 0 ? "a Swiftold!" : "a Swift!"))
        #expect(field.editor.selectedRange() == NSRange(location: 7, length: 0))
        #expect(!(await insertion.finish("Swift")))
        #expect(field.axWrites == 0)
        #expect(field.pasteActions == 1)
        #expect(board.string(forType: .string) == "original clipboard")
    }

    @Test func unconfirmedPasteNeverTriggersASecondWrite() async throws {
        let field = FakeDestination()
        field.allowsPaste = true
        field.ignoresPaste = true
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!(await insertion.finish("once")))
        #expect(!(await insertion.finish("once")))
        #expect(field.pastes == 1)
        #expect(field.writes == 0)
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

    @Test func unreadableClipboardFormatPreservesTheOriginalItem() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let missing = NSPasteboard.PasteboardType("local.firevoice.test.unavailable")
        let provider = UnavailablePasteboardData()
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        item.setDataProvider(provider, forTypes: [missing])
        board.clearContents()
        #expect(board.writeObjects([item]))
        let generation = board.changeCount
        #expect(PasteboardSwap("dictated", board: board) == nil)
        #expect(board.changeCount == generation)
        #expect(board.string(forType: .string) == "original")
        #expect(board.types?.contains(missing) == true)
        withExtendedLifetime(provider) {}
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
        let rtf = Data(#"{\rtf1\ansi original}"#.utf8)
        item.setData(rtf, forType: .rtf)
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
        if !changed { #expect(board.data(forType: .rtf) == rtf) }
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
    var supportsInlineEdits: Bool { supportsRange && supportsWriting }
    var supportsPaste: Bool { allowsPaste }
    var writeResult = true
    var writes = 0
    var pastes = 0
    var restores = 0
    var losesCaretAfterPaste = false
    var allowsPaste = false
    var resultOfPaste: String?
    var ignoresPaste = false
    var delayed = false

    func paste(_ text: String, replacing original: FieldState) -> (() -> Void)? {
        guard allowsPaste, state == original else { return nil }
        pastes += 1
        if ignoresPaste { return { self.restores += 1 } }
        let result = (original.value as NSString).replacingCharacters(
            in: original.range, with: text)
        state = FieldState(
            value: resultOfPaste ?? result,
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

@MainActor
private final class PasteEditor: NSObject, TextDestination {
    let editor = NSTextView()
    let board: NSPasteboard
    let supportsWriting = true
    let supportsInlineEdits = false
    private lazy var pasteItem = AccessibilityDestination.pasteMenuItem(
        in: AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier))
    var supportsPaste: Bool { pasteItem != nil }
    var axWrites = 0
    var pasteActions = 0

    init(board: NSPasteboard) { self.board = board }

    var focusedValue: String? { editor.string }
    func read() -> FieldState? {
        FieldState(value: editor.string, range: editor.selectedRange())
    }
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool {
        axWrites += 1
        return true
    }
    func paste(_ text: String, replacing original: FieldState) -> (() -> Void)? {
        guard let pasteItem else { return nil }
        return AccessibilityDestination.submitPaste(
            text, using: pasteItem, board: board, trace: .standard
        ) {
            self.read() == original
        }
    }

    @objc private func paste(_ sender: Any?) {
        pasteActions += 1
        _ = editor.readSelection(from: board)
    }

    func menu() -> NSMenu {
        let menu = NSMenu(title: "Test")
        menu.addItem(withTitle: "Test", action: nil, keyEquivalent: "").submenu = NSMenu()
        let edit = NSMenuItem(title: "Правка", action: nil, keyEquivalent: "")
        let commands = NSMenu(title: edit.title)
        commands.autoenablesItems = false
        commands.addItem(
            withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        commands.addItem(withTitle: "Вставить", action: #selector(paste(_:)), keyEquivalent: "v")
            .target = self
        edit.submenu = commands
        menu.addItem(edit)
        return menu
    }
}

private final class UnavailablePasteboardData: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {}
}
