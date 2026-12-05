import SwiftUI

@MainActor
final class DictationDisplay: ObservableObject {
    @Published var status = ""
    @Published var text = ""
    @Published var level = 0.0
    @Published var finished = false
}

@MainActor
protocol DictationPresenting: AnyObject {
    var display: DictationDisplay { get }
    func show()
    func hide()
}

@MainActor
final class DictationPanel: DictationPresenting {
    let display = DictationDisplay()
    private lazy var window: NSPanel = {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 110),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(
            rootView: TranscriptView(display: display, dismiss: { [weak self] in self?.hide() }))
        return panel
    }()

    func show() {
        guard !window.isVisible else { return }
        let screen =
            NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            window.setFrameOrigin(
                NSPoint(x: frame.midX - window.frame.width / 2, y: frame.minY + 36))
        }
        window.orderFrontRegardless()
    }

    func hide() { window.orderOut(nil) }
}

private struct TranscriptView: View {
    @ObservedObject var display: DictationDisplay
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "waveform.circle.fill").font(.title2).foregroundStyle(.orange)
                Text(display.status).font(.headline).lineLimit(2)
                Spacer()
                if display.finished {
                    if !display.text.isEmpty {
                        Button {
                            Self.copy(display.text)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .help("Copy transcript")
                    }
                    Button(action: dismiss) { Image(systemName: "xmark.circle") }.help("Dismiss")
                } else {
                    ProgressView(value: display.level).tint(.orange).frame(width: 50)
                }
            }
            if !display.text.isEmpty {
                ScrollViewReader { reader in
                    ScrollView {
                        Text(display.text).frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }.onChange(of: display.text) { _ in reader.scrollTo("end") }
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
