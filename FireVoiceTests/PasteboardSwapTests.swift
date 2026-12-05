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

private final class UnavailablePasteboardData: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {}
}
