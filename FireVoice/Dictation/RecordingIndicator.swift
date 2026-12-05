import AppKit
import QuartzCore

@MainActor
final class RecordingIndicator: NSView {
    static let size = NSSize(width: 46, height: 18)
    private let flame = NSImageView(frame: NSRect(x: 0, y: 1, width: 16, height: 16))
    private let bars = (0..<5).map { _ in CALayer() }
    private var levels = [CGFloat](repeating: 0, count: 5)
    private weak var meter: MicrophoneMeter?
    private var observation: Task<Void, Never>?
    private var reduceMotion = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        flame.image = NSImage(systemSymbolName: "flame.circle.fill", accessibilityDescription: nil)
        flame.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        flame.contentTintColor = NSColor(srgbRed: 1, green: 0.57, blue: 0.29, alpha: 1)
        flame.imageScaling = .scaleProportionallyUpOrDown
        flame.setAccessibilityElement(false)
        addSubview(flame)
        for (index, bar) in bars.enumerated() {
            bar.position = CGPoint(x: 20 + CGFloat(index) * 5.7, y: 9)
            bar.cornerRadius = 1.65
            bar.backgroundColor = NSColor(white: 1, alpha: 0.83).cgColor
            layer?.addSublayer(bar)
        }
        drawBars(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func display(meter next: MicrophoneMeter?, reduceMotion: Bool) {
        let changed = next !== meter
        if changed || self.reduceMotion != reduceMotion {
            self.reduceMotion = reduceMotion
            levels = [CGFloat](repeating: 0, count: 5)
            drawBars(animated: false)
        }
        setAccessibilityLabel(next == nil ? "Processing" : "Recording")
        flame.alphaValue = next == nil ? 0.45 : 1
        guard changed else { return }
        observation?.cancel()
        observation = nil
        meter = next
        guard let next else { return }
        observation = Task { [weak self, stream = next.levels] in
            for await level in stream {
                guard !Task.isCancelled, let self else { return }
                if !self.reduceMotion { self.advance(CGFloat(level)) }
            }
        }
    }

    private func advance(_ level: CGFloat) {
        guard level > 0 || levels.contains(where: { $0 > 0 }) else { return }
        levels.removeFirst()
        levels.append(level)
        drawBars(animated: true)
    }

    private func drawBars(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.075)
        for (index, bar) in bars.enumerated() {
            let taper = 1 - CGFloat(abs(index - 2)) * 0.20
            let height = 3.5 + taper * (1.5 + 9 * levels[index])
            bar.bounds.size = CGSize(width: 3.3, height: height)
        }
        CATransaction.commit()
    }

    func clear() {
        observation?.cancel()
        observation = nil
        meter = nil
        levels = [CGFloat](repeating: 0, count: 5)
        for bar in bars { bar.removeAllAnimations() }
        drawBars(animated: false)
    }
}
