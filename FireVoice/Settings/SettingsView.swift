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
                            ProviderCredentials(providerID: settings.providerID, keys: .shared)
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

struct ProviderCredentials: View {
    let providerID: String
    let keys: ProviderKey
    @State private var key = ""
    @State private var message = ""

    var body: some View {
        SecureField("API key", text: $key)
            .task {
                do {
                    key = try await keys.read(for: providerID)
                } catch { message = error.localizedDescription }
            }
        HStack {
            Text(message).foregroundStyle(.secondary)
            Spacer()
            Button("Save Key") {
                Task {
                    do {
                        try await keys.save(key, for: providerID)
                        message = "Saved"
                    } catch { message = error.localizedDescription }
                }
            }
        }
    }
}
