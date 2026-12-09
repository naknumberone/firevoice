import AppKit
import Testing

@testable import FireVoice

@MainActor
struct PasteboardSwapTests {
    @Test func cancelledDeliveryNeverReplacesTheClipboard() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("original", forType: .string)
        let generation = board.changeCount
        let delivery = Task { @MainActor in
            await PasteboardSwap("cancelled", board: board) == nil
        }
        delivery.cancel()
        #expect(await delivery.value)
        #expect(board.changeCount == generation)
        #expect(board.string(forType: .string) == "original")
    }

    @Test(arguments: [false, true])
    func changeDuringClipboardPreparationAbandonsThePaste(newCopy: Bool) async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("original", forType: .string)
        let generation = board.changeCount
        let swap = await PasteboardSwap("dictated", board: board) {
            if newCopy {
                board.clearContents()
                board.setString("user copy", forType: .string)
            }
            return newCopy
        }
        #expect(swap == nil)
        #expect(board.string(forType: .string) == (newCopy ? "user copy" : "original"))
        if !newCopy { #expect(board.changeCount == generation) }
    }

    @Test func unreadableClipboardFormatPreservesTheOriginalItem() async {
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
        #expect(await PasteboardSwap("dictated", board: board) == nil)
        #expect(board.changeCount == generation)
        #expect(board.string(forType: .string) == "original")
        #expect(board.types?.contains(missing) == true)
        withExtendedLifetime(provider) {}
    }

    @Test func pasteWorksWithAnEmptyClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        let swap = try #require(await PasteboardSwap("first", board: board))
        #expect(board.string(forType: .string) == "first")
        swap.restore()
        #expect(board.string(forType: .string) == nil)
    }

    @Test(arguments: [true, false])
    func clipboardRestorationRespectsNewCopies(changed: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        let rtf = Data(#"{\rtf1\ansi original}"#.utf8)
        item.setData(rtf, forType: .rtf)
        board.clearContents()
        #expect(board.writeObjects([item]))
        #expect(board.string(forType: .string) == "original")
        let swap = try #require(await PasteboardSwap("dictated", board: board))
        #expect(board.string(forType: .string) == "dictated")
        if changed {
            board.clearContents()
            board.setString("new copy", forType: .string)
        }
        swap.restore()
        #expect(board.string(forType: .string) == (changed ? "new copy" : "original"))
        if !changed { #expect(board.data(forType: .rtf) == rtf) }
    }
}

/// The clipboard is read when the key is released, so the paste does not wait for it.
extension PasteboardSwapTests {
    @Test func snapshotTakenAtKeyReleaseHoldsEveryFormatOfTheOriginalItem() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rtf = Data(#"{\rtf1\ansi original}"#.utf8)
        writeOriginal(to: board, rtf: rtf)
        let snapshot = try #require(ClipboardSnapshot(board: board))
        let items = try #require(await snapshot.items(at: board.changeCount))
        try #require(items.count == 1)
        #expect(items[0].string(forType: .string) == "original")
        #expect(items[0].data(forType: .rtf) == rtf)
    }

    @Test func snapshotIsNotReusedAfterTheClipboardChanges() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        writeOriginal(to: board)
        let snapshot = try #require(ClipboardSnapshot(board: board))
        board.clearContents()
        board.setString("newer copy", forType: .string)
        #expect(await snapshot.items(at: board.changeCount) == nil)
    }

    @Test func clipboardOwnedByAnEarlierPasteIsLeftForItsEditorToRead() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        writeOriginal(to: board)
        let earlier = try #require(await PasteboardSwap("first phrase", board: board))
        earlier.restoreAfterPaste()
        #expect(ClipboardSnapshot(board: board) == nil)
        #expect(earlier.ownsClipboard)
        earlier.restore()
    }

    @Test(arguments: [false, true])
    func pasteRestoresTheClipboardFoundAtPasteTime(copiedSinceRelease: Bool) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rtf = Data(#"{\rtf1\ansi original}"#.utf8)
        writeOriginal(to: board, rtf: rtf)
        let snapshot = try #require(ClipboardSnapshot(board: board))
        if copiedSinceRelease {
            board.clearContents()
            board.setString("newer copy", forType: .string)
        }
        let swap = try #require(await PasteboardSwap("dictated", board: board, prepared: snapshot))
        #expect(board.string(forType: .string) == "dictated")
        swap.restore()
        #expect(board.string(forType: .string) == (copiedSinceRelease ? "newer copy" : "original"))
        if !copiedSinceRelease { #expect(board.data(forType: .rtf) == rtf) }
    }

    private func writeOriginal(to board: NSPasteboard, rtf: Data? = nil) {
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        if let rtf { item.setData(rtf, forType: .rtf) }
        board.clearContents()
        #expect(board.writeObjects([item]))
    }
}

private final class UnavailablePasteboardData: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {}
}
