import Carbon.HIToolbox
import KeyboardShortcuts
import SwiftUI

struct ActivationPicker: View {
    @ObservedObject var settings: VoiceSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    Text("Activation key")
                    Spacer(minLength: 8)
                    shortcutControls
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Activation key")
                    shortcutControls
                }
            }
            if settings.binding == .function {
                fnHint
            }
        }
        .padding(14)
        .sheet(isPresented: $settings.recordingBinding) {
            VStack(spacing: 18) {
                Text("Press a keyboard shortcut").font(.headline)
                Text(
                    "Tap and release Fn, Command, Control, or Option, or press a key combination."
                )
                .foregroundStyle(.secondary)
                ShortcutRecorder(settings: settings) { binding in
                    guard settings.recordingBinding else { return }
                    settings.binding = binding
                    settings.recordingBinding = false
                }
                .fixedSize()
                fnHint
                Button("Cancel") { settings.recordingBinding = false }
                    .keyboardShortcut(.cancelAction)
            }.padding(24)
        }
    }

    private var shortcutControls: some View {
        HStack(spacing: 8) {
            Picker("Activation key", selection: $settings.binding) {
                ForEach(ActivationModifier.all, id: \.binding) { modifier in
                    Text(modifier.binding.title).tag(modifier.binding)
                }
                if case .shortcut = settings.binding {
                    Text(settings.binding.title).tag(settings.binding)
                }
            }.labelsHidden().fixedSize()
            Button("Record Shortcut…") { settings.recordingBinding = true }
        }
    }

    private var fnHint: some View {
        Text(
            "If Fn switches input sources, choose “Do Nothing” for the Globe key in System Settings → Keyboard."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ShortcutRecorder: NSViewControllerRepresentable {
    let settings: VoiceSettings
    let save: (ActivationBinding) -> Void

    func makeNSViewController(context: Context) -> ShortcutRecorderController {
        ShortcutRecorderController(settings: settings, save: save)
    }

    func updateNSViewController(_ controller: ShortcutRecorderController, context: Context) {}

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsViewController: ShortcutRecorderController,
        context: Context
    ) -> CGSize? {
        nsViewController.view.intrinsicContentSize
    }
}

@MainActor
final class ShortcutRecorderController: NSViewController {
    private weak var settings: VoiceSettings?
    private let save: (ActivationBinding) -> Void
    private var modifierCandidate: UInt16?
    private var monitor: Any?

    init(settings: VoiceSettings? = nil, save: @escaping (ActivationBinding) -> Void) {
        self.settings = settings
        self.save = save
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = KeyboardShortcuts.RecorderCocoa(shortcut: nil) { [weak self] shortcut in
            guard let shortcut, let self else { return }
            modifierCandidate = nil
            save(
                .shortcut(
                    code: UInt16(shortcut.carbonKeyCode),
                    modifiers: UInt64(shortcut.modifiers.rawValue), label: shortcut.description))
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window, monitor == nil else { return }
        settings?.captureRecordingEvent = { [weak self] type, event in
            guard let self, view.window?.isKeyWindow == true,
                type == .flagsChanged || type == .keyDown,
                let keyEvent = NSEvent(cgEvent: event)
            else { return false }
            return observe(keyEvent)
        }
        // Also record locally when the global event tap is unavailable.
        let events: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            guard let self, let window = view.window, window.isKeyWindow,
                event.window == nil || event.window === window
            else { return event }
            return observe(event) ? nil : event
        }
        window.initialFirstResponder = view
        window.makeFirstResponder(view)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if let monitor { NSEvent.removeMonitor(monitor) }
        settings?.captureRecordingEvent = nil
        monitor = nil
        modifierCandidate = nil
    }

    @discardableResult
    func observe(_ event: NSEvent) -> Bool {
        let code = event.keyCode
        guard event.type == .flagsChanged,
            let modifier = ActivationModifier.all.first(where: { $0.code == code })
        else {
            modifierCandidate = nil
            return false
        }
        let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        if flags.isDisjoint(with: ActivationModifier.flags), modifierCandidate == code {
            modifierCandidate = nil
            save(modifier.binding)
        } else {
            modifierCandidate = modifier.isAlone(in: flags) && modifierCandidate == nil ? code : nil
        }
        return true
    }
}
