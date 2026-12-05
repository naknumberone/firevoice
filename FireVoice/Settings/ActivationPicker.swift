import SwiftUI

struct ActivationPicker: View {
    @ObservedObject var settings: VoiceSettings

    var body: some View {
        Picker("Activation key", selection: $settings.binding) {
            Text("Left Option").tag(ActivationBinding.leftOption)
            Text("Right Option").tag(ActivationBinding.rightOption)
            if case .shortcut = settings.binding {
                Text(settings.binding.title).tag(settings.binding)
            }
        }
        Button("Record Shortcut…") { settings.recordingBinding = true }
            .sheet(isPresented: $settings.recordingBinding) {
                VStack(spacing: 18) {
                    Text("Press a keyboard shortcut").font(.headline)
                    Text("Use ⌘, ⌥, or ⌃ with another key.").foregroundStyle(.secondary)
                    ShortcutRecorder { binding in
                        if let binding { settings.binding = binding }
                        settings.recordingBinding = false
                    }.frame(height: 1)
                    Button("Cancel") { settings.recordingBinding = false }
                }.padding(24)
            }
    }
}
