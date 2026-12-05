import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: VoiceSettings
    let controller: DictationController
    @State private var page: Int? = 0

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
                            ActivationPicker(settings: settings)
                        }
                        Section("Transcription") {
                            Picker("Provider", selection: $settings.providerID) {
                                ForEach(controller.providers, id: \.id) { provider in
                                    Text(provider.name).tag(provider.id)
                                }
                            }
                            ProviderCredentials(providerID: settings.providerID)
                                .id(settings.providerID)
                        }
                        AccessSettings { controller.refreshKeyboard() }
                    }.formStyle(.grouped)
                }
                .padding(24)
            } else {
                DictionaryView(settings: settings)
            }
        }
        .frame(minWidth: 620, minHeight: 420)
        .tint(.orange)
    }
}

private struct ProviderCredentials: View {
    let providerID: String
    @State private var key = ""
    @State private var message = ""

    var body: some View {
        SecureField("API key", text: $key)
            .onAppear {
                do {
                    key = try ProviderKey.read(for: providerID)
                } catch { message = error.localizedDescription }
            }
        HStack {
            Text(message).foregroundStyle(.secondary)
            Spacer()
            Button("Save Key") {
                do {
                    try ProviderKey.save(key, for: providerID)
                    message = "Saved"
                } catch { message = error.localizedDescription }
            }
        }
    }
}
