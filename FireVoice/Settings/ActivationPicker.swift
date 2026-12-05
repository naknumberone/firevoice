import Carbon.HIToolbox
import KeyboardShortcuts
import SwiftUI

struct ActivationPicker: View {
    @ObservedObject var settings: VoiceSettings

    var body: some View {
        HStack {
            Text("Activation key")
            Spacer()
            Picker("Activation key", selection: $settings.binding) {
                Text("Left Option").tag(ActivationBinding.leftOption)
                Text("Right Option").tag(ActivationBinding.rightOption)
                if case .shortcut = settings.binding {
                    Text(settings.binding.title).tag(settings.binding)
                }
            }.labelsHidden().fixedSize()
        }.padding(14)
        Divider()
        Button("Record Shortcut…") { settings.recordingBinding = true }
            .padding(14)
            .sheet(isPresented: $settings.recordingBinding) {
                VStack(spacing: 18) {
                    Text("Press a keyboard shortcut").font(.headline)
                    Text("Tap an Option key, or press ⌘, ⌥, or ⌃ with another key.")
                        .foregroundStyle(.secondary)
                    ShortcutRecorder { binding in
                        guard settings.recordingBinding else { return }
                        settings.binding = binding
                        settings.recordingBinding = false
                    }
                    .fixedSize()
                    Button("Cancel") { settings.recordingBinding = false }
                        .keyboardShortcut(.cancelAction)
                }.padding(24)
            }
    }
}

private struct ShortcutRecorder: NSViewControllerRepresentable {
    let save: (ActivationBinding) -> Void

    func makeNSViewController(context: Context) -> ShortcutRecorderController {
        ShortcutRecorderController(save: save)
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
    private let save: (ActivationBinding) -> Void
    private var optionCandidate: UInt16?
    private var monitor: Any?

    init(save: @escaping (ActivationBinding) -> Void) {
        self.save = save
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = KeyboardShortcuts.RecorderCocoa(shortcut: nil) { [weak self] shortcut in
            guard let shortcut, let self else { return }
            optionCandidate = nil
            save(
                .shortcut(
                    code: UInt16(shortcut.carbonKeyCode),
                    modifiers: UInt64(shortcut.modifiers.rawValue), label: shortcut.description))
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard let window = view.window, monitor == nil else { return }
        window.initialFirstResponder = view
        window.makeFirstResponder(view)
        let events: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            if let self, event.window === view.window, event.window?.isKeyWindow == true {
                observe(event)
            }
            return event
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        optionCandidate = nil
    }

    func observe(_ event: NSEvent) {
        let code = event.keyCode
        guard event.type == .flagsChanged, code == kVK_Option || code == kVK_RightOption else {
            optionCandidate = nil
            return
        }
        let modifiers = event.modifierFlags.intersection([
            .option, .command, .control, .shift, .function
        ])
        if modifiers.isEmpty, optionCandidate == code {
            optionCandidate = nil
            save(code == kVK_Option ? .leftOption : .rightOption)
        } else {
            optionCandidate = modifiers == .option && optionCandidate == nil ? code : nil
        }
    }
}
