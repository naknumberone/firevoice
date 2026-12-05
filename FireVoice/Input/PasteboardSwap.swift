import AppKit

@MainActor
struct PasteboardSwap {
    private let board: NSPasteboard
    private let previous: [NSPasteboardItem]
    private let changeCount: Int

    init?(_ text: String, board: NSPasteboard = .general, canReplace: () -> Bool = { true }) async {
        let originalCount = board.changeCount
        guard !Task.isCancelled,
            let items = await Self.snapshot(named: board.name, at: originalCount),
            !Task.isCancelled, canReplace(), board.changeCount == originalCount
        else { return nil }
        self.board = board
        previous = items
        let ownedCount = board.prepareForNewContents(with: .currentHostOnly)
        guard board.setString(text, forType: .string) else {
            if board.changeCount == ownedCount, !items.isEmpty { board.writeObjects(items) }
            return nil
        }
        guard board.changeCount == ownedCount else { return nil }
        changeCount = ownedCount
    }

    @concurrent
    private static func snapshot(named name: NSPasteboard.Name, at generation: Int) async
        -> sending [NSPasteboardItem]?
    {
        let board = NSPasteboard(name: name)
        guard board.changeCount == generation else { return nil }
        var items: [NSPasteboardItem] = []
        guard let originals = board.pasteboardItems else { return nil }
        for item in originals {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard !Task.isCancelled, let data = item.data(forType: type),
                    copy.setData(data, forType: type)
                else {
                    return nil
                }
            }
            guard !copy.types.isEmpty else { return nil }
            items.append(copy)
        }
        return items
    }

    var ownsClipboard: Bool { board.changeCount == changeCount }

    func restore() {
        guard ownsClipboard else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !previous.isEmpty { board.writeObjects(previous) }
    }
}
