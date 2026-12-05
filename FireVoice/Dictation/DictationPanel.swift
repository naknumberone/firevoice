import AppKit

@MainActor
protocol DictationPresenting: AnyObject {
    var isVisible: Bool { get }
    func show(_ text: String, animatingWords: Bool)
    func hide()
}

@MainActor
final class DictationPanel: DictationPresenting {
    private lazy var surface = TranscriptSurface(frame: .zero)
    private(set) var isVisible = false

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
        panel.contentView = surface
        return panel
    }()

    func show(_ text: String, animatingWords: Bool) {
        let panel = window
        guard
            let screen = (isVisible ? panel.screen : nil)
                ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main
        else { return }
        let frame = screen.visibleFrame
        let size = surface.update(
            text, animatingWords: animatingWords,
            limit: min(365, max(60, frame.width - 64)),
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let rect = NSRect(
            x: (frame.midX - size.width / 2).rounded(), y: frame.minY + 36,
            width: size.width, height: size.height)
        if panel.frame != rect { panel.setFrame(rect, display: false) }
        if !isVisible { panel.orderFrontRegardless() }
        isVisible = true
    }

    func hide() {
        guard isVisible else { return }
        window.orderOut(nil)
        surface.clear()
        isVisible = false
    }
}

@MainActor
final class TranscriptSurface: NSView {
    private let textView = NSTextView(usingTextLayoutManager: false)
    private let scroll = NSScrollView()
    private struct Presentation: Equatable {
        let text: String
        let isTranscript: Bool
        let widthLimit: CGFloat
        let reduceMotion: Bool
    }

    private var presentation: Presentation?
    private let font = NSFont.systemFont(ofSize: 16, weight: .medium)
    private let ink = NSColor(srgbRed: 1, green: 0.97, blue: 0.93, alpha: 1)
    private var reveal = TranscriptReveal()
    private var pending: [TranscriptReveal.Word] = []
    private var animation: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.backgroundColor =
            NSColor(srgbRed: 0.17, green: 0.14, blue: 0.13, alpha: 1).cgColor
        layer?.borderWidth = 0.75
        layer?.borderColor =
            NSColor(srgbRed: 0.79, green: 0.56, blue: 0.40, alpha: 0.48).cgColor
        textView.drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        scroll.drawsBackground = false
        scroll.documentView = textView
        addSubview(scroll)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @discardableResult
    func update(
        _ text: String, animatingWords: Bool, limit: CGFloat, reduceMotion: Bool
    ) -> NSSize {
        guard let container = textView.textContainer, let layout = textView.layoutManager else {
            return frame.size
        }
        let next = Presentation(
            text: text, isTranscript: animatingWords, widthLimit: limit, reduceMotion: reduceMotion)
        guard next != presentation else { return frame.size }
        presentation = next
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.lineBreakMode = .byWordWrapping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: ink, .paragraphStyle: paragraph
        ]
        let value = NSAttributedString(string: text, attributes: attributes)
        let width = animatingWords ? limit : min(limit, max(30, ceil(value.size().width)))
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        textView.textStorage?.setAttributedString(value)
        layout.ensureLayout(for: container)
        let height = max(21, ceil(layout.usedRect(for: container).height))
        let viewport = min(160, height)
        let size = NSSize(width: width + 36, height: viewport + 24)
        setFrameSize(size)
        scroll.frame = NSRect(x: 18, y: 12, width: width, height: viewport)
        textView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: height - viewport))
        updateAnimation(text: text, animated: animatingWords && !reduceMotion)
        return size
    }

    private func updateAnimation(text: String, animated: Bool) {
        animation?.cancel()
        let entireText = NSRange(location: 0, length: text.utf16.count)
        textView.layoutManager?.removeTemporaryAttribute(
            .foregroundColor, forCharacterRange: entireText)
        pending.removeAll()
        guard animated else {
            reveal = TranscriptReveal()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        reveal.update(text, at: now)
        pending = reveal.words.filter { $0.opacity(at: now) < 1 }
        paint(at: now)
        guard !pending.isEmpty else { return }
        animation = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { return }
                paint(at: ProcessInfo.processInfo.systemUptime)
                if pending.isEmpty { return }
            }
        }
    }

    private func paint(at now: TimeInterval) {
        guard let layout = textView.layoutManager else { return }
        pending.removeAll { word in
            let alpha = word.opacity(at: now)
            if alpha == 1 {
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: word.range)
            } else {
                layout.addTemporaryAttribute(
                    .foregroundColor, value: ink.withAlphaComponent(alpha),
                    forCharacterRange: word.range)
            }
            return alpha == 1
        }
    }

    func clear() {
        animation?.cancel()
        animation = nil
        presentation = nil
        reveal = TranscriptReveal()
        pending.removeAll()
        textView.string = ""
    }
}
