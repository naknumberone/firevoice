import AppKit

@MainActor
protocol DictationPresenting: AnyObject {
    var isVisible: Bool { get }
    func show(_ text: String)
    func hide()
}

@MainActor
final class DictationPanel: DictationPresenting {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let scroll = NSScrollView()
    private lazy var window: NSPanel = {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        panel.contentView = background
        label.font = .systemFont(ofSize: 15)
        label.isSelectable = false
        scroll.drawsBackground = false
        scroll.documentView = label
        background.addSubview(scroll)
        return panel
    }()

    private(set) var isVisible = false

    func show(_ text: String) {
        let panel = window
        guard !isVisible || label.stringValue != text else { return }
        label.stringValue = text
        let width = min(390, max(24, ceil(label.attributedStringValue.size().width) + 6))
        let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        let height = max(20, ceil(label.cell?.cellSize(forBounds: bounds).height ?? 20))
        let viewport = min(156, height)
        let size = NSSize(width: width + 28, height: viewport + 20)
        let screen =
            (isVisible ? panel.screen : nil)
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        panel.setFrame(
            NSRect(
                x: frame.midX - size.width / 2, y: frame.minY + 36,
                width: size.width, height: size.height), display: false)
        scroll.frame = NSRect(x: 14, y: 10, width: width, height: viewport)
        label.frame = NSRect(x: 0, y: 0, width: width, height: height)
        label.scrollToVisible(
            NSRect(x: 0, y: label.isFlipped ? height - 1 : 0, width: 1, height: 1))
        if !isVisible { panel.orderFrontRegardless() }
        isVisible = true
    }

    func hide() {
        guard isVisible else { return }
        window.orderOut(nil)
        isVisible = false
    }
}
