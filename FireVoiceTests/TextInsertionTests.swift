import AppKit
import Carbon.HIToolbox
import Testing

@testable import FireVoice

@MainActor
struct TextInsertionTests {
    @Test(arguments: [0, 3])
    func sendsOneCommandVAndTheEditorChoosesWhatToReplace(selectionLength: Int) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original clipboard", forType: .string)
        let editor = NSTextView()
        editor.string = "use old"
        editor.setSelectedRange(NSRange(location: 4, length: selectionLength))
        var events: [CGEventType] = []
        let submitted = await TextInsertion.submit("new", to: 42, board: board) { event, pid in
            #expect(pid == 42)
            #expect(event.flags == .maskCommand)
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == kVK_ANSI_V)
            events.append(event.type)
            if event.type == .keyDown { #expect(editor.readSelection(from: board)) }
        } isCurrent: {
            true
        }
        #expect(submitted)
        #expect(events == [.keyDown, .keyUp])
        #expect(editor.string == (selectionLength == 0 ? "use newold" : "use new"))
        try await waitFor { board.string(forType: .string) == "original clipboard" }
    }

    @Test func aDelayedPasteReadsItsOwnPhraseBeforeTheNextPaste() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let first = try #require(await PasteboardSwap("first phrase", board: board))
        first.restoreAfterPaste()
        let next = Task { await PasteboardSwap("second phrase", board: board) }
        #expect(board.string(forType: .string) == "first phrase")
        let second = try #require(await next.value)
        #expect(board.string(forType: .string) == "second phrase")
        second.restore()
        #expect(board.string(forType: .string) == "original")
    }

    @Test func focusLostDuringClipboardPreparationSendsNoKeys() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("clipboard", forType: .string)
        var checks = 0
        let sent = await TextInsertion.submit("private", to: 42, board: board) { _, _ in
            Issue.record("Sent a key to another window")
        } isCurrent: {
            checks += 1
            return checks == 1
        }
        #expect(!sent)
        #expect(board.string(forType: .string) == "clipboard")
    }
}

@MainActor
final class PasteSpy {
    var phrases: [String] = []
    var acceptsPaste = true
    var insertion: TextInsertion {
        TextInsertion { text in
            self.phrases.append(text)
            return self.acceptsPaste
        }
    }
}
