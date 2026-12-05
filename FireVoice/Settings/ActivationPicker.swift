import KeyboardShortcuts
import SwiftUI

struct ActivationPicker: View {
    @State private var draft: KeyboardShortcuts.Shortcut?
    @ObservedObject var settings: VoiceSettings

    var body: some View {
        Picker("Activation key", selection: $settings.binding) {
            Text("Left Option").tag(ActivationBinding.leftOption)
            Text("Right Option").tag(ActivationBinding.rightOption)
            if case .shortcut = settings.binding {
                Text(settings.binding.title).tag(settings.binding)
            }
        }
        Button("Record Shortcut…") {
            draft = nil
            settings.recordingBinding = true
        }
        .sheet(isPresented: $settings.recordingBinding) {
            VStack(spacing: 18) {
                Text("Press a keyboard shortcut").font(.headline)
                Text("Use ⌘, ⌥, or ⌃ with another key.").foregroundStyle(.secondary)
                KeyboardShortcuts.Recorder(shortcut: $draft) { shortcut in
                    guard let shortcut else { return }
                    settings.binding = .shortcut(
                        code: UInt16(shortcut.carbonKeyCode),
                        modifiers: UInt64(shortcut.modifiers.rawValue),
                        label: shortcut.description)
                    settings.recordingBinding = false
                }
                Button("Cancel") { settings.recordingBinding = false }
            }.padding(24)
        }
    }
}
