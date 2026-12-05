import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: VoiceSettings
    @State private var page: Int? = 0
    @State private var key = ""
    @State private var message = ""

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Label("Dictionary", systemImage: "text.book.closed").tag(0)
                Label("Dictation", systemImage: "waveform").tag(1)
            }
            .navigationSplitViewColumnWidth(165)
        } detail: {
            if page == 1 {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Dictation").font(.largeTitle.bold())
                    Form {
                        Section("Keyboard") {
                            Picker("Activation key", selection: $settings.binding) {
                                Text("Left Option").tag(ActivationBinding.leftOption)
                                Text("Right Option").tag(ActivationBinding.rightOption)
                            }
                        }
                        Section("Transcription") {
                            Picker("Provider", selection: $settings.providerID) {
                                Text("Soniox").tag("soniox")
                            }
                            SecureField("API key", text: $key)
                            HStack {
                                Text(message).foregroundStyle(.secondary)
                                Spacer()
                                Button("Save Key") {
                                    do {
                                        try ProviderKey.save(key, for: settings.providerID)
                                        message = "Saved"
                                    } catch { message = error.localizedDescription }
                                }
                            }
                        }
                    }.formStyle(.grouped)
                }
                .padding(24)
                .task(id: settings.providerID) {
                    do {
                        key = try ProviderKey.read(for: settings.providerID)
                        message = ""
                    } catch {
                        key = ""
                        message = error.localizedDescription
                    }
                }
            } else {
                DictionaryView(settings: settings)
            }
        }
        .frame(minWidth: 620, minHeight: 420)
        .tint(.orange)
    }
}
