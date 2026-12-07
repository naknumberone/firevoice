import AppKit
import QuartzCore

enum DictationContent {
    case recording(MicrophoneMeter)
    case processing
    case livePreview(String)
    case error(accessibilityLabel: String)

    var text: String {
        switch self {
        case .recording, .processing, .error: ""
        case .livePreview(let text): text
        }
    }
}

@MainActor
protocol DictationPresenting: AnyObject {
    var isVisible: Bool { get }
    func show(_ content: DictationContent)
    func hide()
}

extension DictationPresenting {
    func handleFailure(_ error: Error) {
        if case DictationError.noSpeech = error {
            hide()
        } else {
            show(.error(accessibilityLabel: error.localizedDescription))
        }
    }
}

@MainActor
final class DictationPanel: DictationPresenting {
    private lazy var surface = TranscriptSurface(frame: .zero)
    private(set) var isVisible = false
    private let clock: DictationClock
    private var errorDismissal: Task<Void, Never>?

    init(clock: DictationClock = .continuous) { self.clock = clock }

    private lazy var window: NSPanel = {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = surface
        return panel
    }()

    func show(_ content: DictationContent) {
        errorDismissal?.cancel()
        let panel = window
        guard
            let screen = (isVisible ? panel.screen : nil)
                ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main
        else { return }
        let size = surface.update(
            content, limit: min(360, max(80, screen.visibleFrame.width - 32)),
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
        let rect = Self.placement(size: size, screen: screen.frame)
        if panel.frame != rect { panel.setFrame(rect, display: false) }
        if !isVisible { panel.orderFrontRegardless() }
        isVisible = true
        if case .error = content {
            errorDismissal = Task { [weak self, clock] in
                do { try await clock.sleep(for: .seconds(2)) } catch { return }
                self?.hide()
            }
        }
    }

    static func placement(size: NSSize, screen: NSRect) -> NSRect {
        NSRect(
            x: (screen.midX - size.width / 2).rounded(), y: screen.minY + 4,
            width: size.width, height: size.height)
    }

    func hide() {
        errorDismissal?.cancel()
        errorDismissal = nil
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
    private let indicator = RecordingIndicator(
        frame: NSRect(origin: .zero, size: RecordingIndicator.size))
    private let errorIcon = NSImageView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
    private let backdrop = CAGradientLayer()
    private enum Layout { case text, recording, error }

    private struct Presentation: Equatable {
        let text: String
        let layout: Layout
        let widthLimit: CGFloat
        let reduceMotion: Bool
        let reduceTransparency: Bool
    }

    private var presentation: Presentation?
    private let font = NSFont.systemFont(ofSize: 13, weight: .regular)
    private let ink = NSColor(white: 1, alpha: 0.96)
    private var reveal = TranscriptReveal()
    private var pending: [TranscriptReveal.Word] = []
    private var animation: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.22).cgColor
        backdrop.startPoint = CGPoint(x: 0.5, y: 1)
        backdrop.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(backdrop)
        addSubview(indicator)
        errorIcon.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        errorIcon.symbolConfiguration = NSImage.SymbolConfiguration(
            pointSize: 14, weight: .semibold)
        errorIcon.contentTintColor = NSColor(srgbRed: 1, green: 0.53, blue: 0.39, alpha: 1)
        errorIcon.imageScaling = .scaleProportionallyUpOrDown
        errorIcon.setAccessibilityElement(true)
        errorIcon.setAccessibilityRole(.image)
        addSubview(errorIcon)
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
        _ content: DictationContent, limit: CGFloat, reduceMotion: Bool,
        reduceTransparency: Bool = false
    ) -> NSSize {
        let text = content.text
        let layout = configureIndicator(for: content, reduceMotion: reduceMotion)
        let next = Presentation(
            text: text, layout: layout,
            widthLimit: limit, reduceMotion: reduceMotion, reduceTransparency: reduceTransparency)
        guard next != presentation else { return frame.size }
        presentation = next
        if layout != .recording && !indicator.isHidden { indicator.clear() }
        indicator.isHidden = layout != .recording
        errorIcon.isHidden = layout != .error
        let padding: CGFloat = 8
        let hasText = !text.allSatisfy(\.isWhitespace)
        let textSize = hasText ? layoutText(text, width: max(1, limit - 2 * padding)) : .zero
        let viewport = min(textSize.height, 104)
        let contentSize =
            switch layout {
            case .recording: RecordingIndicator.size
            case .error: errorIcon.frame.size
            case .text: NSSize(width: textSize.width, height: viewport)
            }
        let height = contentSize.height + 8
        let size = NSSize(width: 2 * padding + contentSize.width, height: height)
        setFrameSize(size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.frame = bounds
        backdrop.colors = [
            NSColor(white: 0.075, alpha: reduceTransparency ? 1 : 0.83).cgColor,
            NSColor(white: 0.19, alpha: reduceTransparency ? 1 : 0.72).cgColor
        ]
        layer?.cornerRadius = min(height / 2, 13)
        CATransaction.commit()
        let origin = NSPoint(x: padding, y: floor((height - contentSize.height) / 2))
        indicator.setFrameOrigin(origin)
        errorIcon.setFrameOrigin(origin)
        scroll.isHidden = !hasText
        if hasText {
            scroll.frame = NSRect(
                x: padding, y: floor((height - viewport) / 2),
                width: textSize.width, height: viewport)
            textView.frame = NSRect(origin: .zero, size: textSize)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: textSize.height - viewport))
        }
        updateAnimation(text: text, animated: hasText && !reduceMotion)
        return size
    }

    private func configureIndicator(for content: DictationContent, reduceMotion: Bool) -> Layout {
        switch content {
        case .recording(let meter):
            indicator.display(meter: meter, reduceMotion: reduceMotion)
            return .recording
        case .processing:
            indicator.display(meter: nil, reduceMotion: reduceMotion)
            return .recording
        case .error(let label):
            errorIcon.setAccessibilityLabel(label)
            return .error
        case .livePreview:
            return .text
        }
    }

    private func layoutText(_ text: String, width: CGFloat) -> NSSize {
        guard let container = textView.textContainer, let layout = textView.layoutManager else {
            return .zero
        }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        textView.textStorage?.setAttributedString(
            NSAttributedString(
                string: text,
                attributes: [
                    .font: font, .foregroundColor: ink
                ]))
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        let line = ceil(layout.defaultLineHeight(for: font))
        let height = max(line, ceil(used.height))
        return NSSize(width: height > line ? width : min(width, ceil(used.maxX)), height: height)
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
                    .foregroundColor, value: ink.withAlphaComponent(alpha * ink.alphaComponent),
                    forCharacterRange: word.range)
            }
            return alpha == 1
        }
    }

    func clear() {
        indicator.clear()
        animation?.cancel()
        animation = nil
        presentation = nil
        reveal = TranscriptReveal()
        pending.removeAll()
        textView.string = ""
    }
}
