import AppKit

@MainActor
struct PasteboardSwap {
    private let board: NSPasteboard
    private let previous: [NSPasteboardItem]
    private let changeCount: Int

    init?(_ text: String, board: NSPasteboard = .general) {
        let originalCount = board.changeCount
        var items: [NSPasteboardItem] = []
        guard let originals = board.pasteboardItems else { return nil }
        for item in originals {
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type), !copy.setData(data, forType: type) {
                    return nil
                }
            }
            guard !copy.types.isEmpty else { return nil }
            items.append(copy)
        }
        guard board.changeCount == originalCount else { return nil }
        self.board = board
        previous = items
        let ownedCount = board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(text, forType: .string) else {
            if board.changeCount == ownedCount, !items.isEmpty { board.writeObjects(items) }
            return nil
        }
        changeCount = board.changeCount
    }

    var ownsClipboard: Bool { board.changeCount == changeCount }

    func restore() {
        guard ownsClipboard else { return }
        board.clearContents()
        if !previous.isEmpty { board.writeObjects(previous) }
    }
}
