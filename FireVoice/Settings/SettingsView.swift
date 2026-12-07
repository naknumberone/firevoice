import SwiftUI

struct SettingsView: View {
    enum Page: String, CaseIterable {
        case dictionary = "Dictionary"
        case settings = "Settings"
        case history = "History"
        case errors = "Errors"

        var symbol: String {
            switch self {
            case .dictionary: "text.book.closed"
            case .settings: "gearshape"
            case .history: "clock.arrow.circlepath"
            case .errors: "exclamationmark.triangle"
            }
        }
    }

    @ObservedObject var settings: VoiceSettings
    let controller: DictationController
    @State private var page: Page

    init(
        settings: VoiceSettings, controller: DictationController, initialPage: Page = .dictionary
    ) {
        self.settings = settings
        self.controller = controller
        _page = State(initialValue: initialPage)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 9) {
                    Image(systemName: FireAppearance.flameSymbol)
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(Color(nsColor: FireAppearance.flameColor))
                        .accessibilityHidden(true)
                    Text("Fire Voice").font(.system(size: 19, weight: .semibold))
                }
                .padding(.leading, 9)
                VStack(spacing: 4) {
                    ForEach(Page.allCases, id: \.self) { item in
                        Button {
                            page = item
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol).frame(width: 19)
                                Text(item.rawValue)
                                Spacer()
                            }
                            .font(.system(size: 14, weight: page == item ? .semibold : .regular))
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .foregroundStyle(page == item ? FireAppearance.accent : Color.primary)
                            .background(
                                page == item ? FireAppearance.selection : .clear,
                                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.\(item.rawValue)")
                        .accessibilityAddTraits(page == item ? .isSelected : [])
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.top, 44).frame(width: 172)
            Group {
                switch page {
                case .dictionary:
                    DictionaryView(
                        settings: settings,
                        termIssue: { controller.selectedProvider?.termIssue(for: $0)?.description })
                case .settings: preferences
                case .history:
                    HistoryView(
                        store: controller.history,
                        providerName: { id in
                            controller.providers.first { $0.id == id }?.name.description ?? id
                        },
                        retry: controller.retryHistory)
                case .errors: ErrorsView(history: controller.errors)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .fireSurface(FireAppearance.page, radius: 16)
            .padding([.top, .bottom, .trailing], 8)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(FireAppearance.sidebar)
        .frame(minWidth: 650, minHeight: 420)
        .tint(FireAppearance.accent)
    }

    private var preferences: some View {
        SettingsPage {
            Text("Settings").font(.title.bold())
            VStack(alignment: .leading, spacing: 20) {
                SettingsCard("Keyboard") { ActivationPicker(settings: settings) }
                SettingsCard("Transcription") {
                    HStack {
                        Text("Provider")
                        Spacer()
                        Picker("Provider", selection: $settings.providerID) {
                            ForEach(controller.providers, id: \.id) { provider in
                                Text(provider.name.description).tag(provider.id)
                            }
                        }.labelsHidden().fixedSize()
                            .accessibilityIdentifier("dictation.provider")
                    }.padding(14)
                    Divider()
                    HStack {
                        Text("Live transcription")
                        Spacer()
                        Picker("Live transcription", selection: $settings.livePolicy) {
                            ForEach(LivePolicy.allCases, id: \.self) { policy in
                                Text(policy.title).tag(policy)
                            }
                        }.labelsHidden().fixedSize()
                    }.padding(14)
                    Divider()
                    ProviderCredentials(
                        providerID: settings.providerID, save: controller.saveKey
                    )
                    .id(settings.providerID).padding(14)
                }
                AccessSettings()
            }.padding(1)
        }
    }
}

struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                content
            }
            .padding(26)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fireSurface()
        }
    }
}

struct ProviderCredentials: View {
    let providerID: String
    let save: (String, String) async throws -> Void
    @State private var key = ""
    @State private var message = ""
    @State private var saving = false
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SecureField("Enter or replace API key", text: $key)
                .accessibilityIdentifier("credentials.\(providerID)")
                .textFieldStyle(.roundedBorder)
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
                    .accessibilityIdentifier("credentials.save")
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.disabled(saving)
        }
    }

    private func persist(_ value: String) {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await save(value, providerID)
                key = ""
                message = value.isEmpty ? "Removed" : "Saved"
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
