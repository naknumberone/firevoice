import AppKit

@MainActor
final class PasteboardSwap {
    fileprivate static var pending: [NSPasteboard.Name: PasteboardSwap] = [:]
    private let board: NSPasteboard
    private let previous: [NSPasteboardItem]
    private let changeCount: Int
    private let contents: PasteContents

    init?(
        _ text: String, board: NSPasteboard = .general, prepared: ClipboardSnapshot? = nil,
        canReplace: () -> Bool = { true }
    ) async {
        // A queued ⌘V in another app must never receive the next transcript.
        let deadline = ContinuousClock.now + .seconds(1)
        while let prior = Self.pending[board.name], prior.ownsClipboard {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return nil }
        }
        let originalCount = board.changeCount
        guard !Task.isCancelled else { return nil }
        var saved = await prepared?.items(at: originalCount)
        if saved == nil { saved = await Self.snapshot(named: board.name, at: originalCount) }
        guard let items = saved, !Task.isCancelled, canReplace(),
            board.changeCount == originalCount
        else { return nil }
        self.board = board
        previous = items
        contents = PasteContents(text)
        let item = NSPasteboardItem()
        guard item.setDataProvider(contents, forTypes: [.string]) else { return nil }
        let ownedCount = board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else {
            if board.changeCount == ownedCount, !items.isEmpty { board.writeObjects(items) }
            return nil
        }
        guard board.changeCount == ownedCount else { return nil }
        changeCount = ownedCount
        Self.pending[board.name] = self
    }

    @concurrent
    fileprivate static func snapshot(named name: NSPasteboard.Name, at generation: Int) async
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

    func restoreAfterPaste() {
        // Keyboard delivery is asynchronous. Let a slow editor request the string
        // before restoring the board, even if the recording has already ended.
        contents.onRead = { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                self?.restore()
            }
        }
    }

    func restore() {
        guard Self.pending[board.name] === self else { return }
        Self.pending[board.name] = nil
        guard ownsClipboard else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !previous.isEmpty { board.writeObjects(previous) }
    }
}

/// The clipboard as it was when the key was released, read while the transcript is on its way.
@MainActor
final class ClipboardSnapshot {
    private let generation: Int
    private var items: [NSPasteboardItem]?
    private var reading: Task<Void, Never>?

    /// Fails while an earlier paste owns the clipboard. Reading its phrase would look like the
    /// editor's read and restore the clipboard too early.
    init?(board: NSPasteboard = .general) {
        if PasteboardSwap.pending[board.name]?.ownsClipboard == true { return nil }
        generation = board.changeCount
        reading = Task { [weak self, name = board.name, generation] in
            let items = await PasteboardSwap.snapshot(named: name, at: generation)
            self?.items = items
        }
    }

    /// The saved items, or nil if the clipboard has changed since or could not be read.
    func items(at generation: Int) async -> [NSPasteboardItem]? {
        guard generation == self.generation else { return nil }
        await reading?.value
        return items
    }
}

@MainActor
private final class PasteContents: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private var wasRead = false
    var onRead: (() -> Void)? {
        didSet { if wasRead { onRead?() } }
    }

    init(_ text: String) { self.text = text }

    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        item.setString(text, forType: type)
        Task { @MainActor in
            wasRead = true
            onRead?()
        }
    }
}
