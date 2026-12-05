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
    @State private var saving = false
    @State private var confirmRemoval = false

    var body: some View {
        SecureField("Enter or replace API key", text: $key)
            .disabled(saving)
        HStack {
            Text(message).foregroundStyle(.secondary)
            Spacer()
            Button("Remove Key…") { confirmRemoval = true }
                .confirmationDialog(
                    "Remove this provider’s saved API key?", isPresented: $confirmRemoval
                ) {
                    Button("Remove Key", role: .destructive) { persist("") }
                }
            Button("Save Key") { persist(key) }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.disabled(saving)
    }

    private func persist(_ value: String) {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await keys.save(value, for: providerID)
                key = ""
                message = value.isEmpty ? "Removed" : "Saved"
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
