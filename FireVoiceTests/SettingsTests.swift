import SwiftUI
import Testing

@testable import FireVoice

@MainActor
struct SettingsTests {
    @Test func openingAndSwitchingCredentialFieldsNeverLoadsSavedSecrets() async {
        let backend = TestKeychain()
        let keys = backend.makeStore()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 350, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: true)
        for id in ["soniox", "openai", "soniox"] {
            var appeared = false
            let host = NSHostingView(
                rootView: ProviderCredentials(providerID: id) { try await keys.save($0, for: $1) }
                    .onAppear { appeared = true })
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { wait in DispatchQueue.main.async { wait.resume() } }
            #expect(appeared)
        }
        #expect(backend.state.withLock { $0.reads.isEmpty })
    }

    @Test func pickerOffersBothProvidersAndRestoresSelection() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        let controller = DictationController(settings: settings)
        let options = controller.providers.map(\.id)
        #expect(options.contains("openai"))
        #expect(options.contains("soniox"))
        for id in ["openai", "soniox"] {
            settings.providerID = id
            #expect(VoiceSettings(defaults: defaults).providerID == id)
        }
    }

    @Test func freshInstallUsesRecordedOpenAIAndRestoresExplicitChoices() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        #expect(settings.providerID == "openai")
        #expect(settings.livePolicy == .never)
        for policy in LivePolicy.allCases {
            settings.livePolicy = policy
            settings.providerID = "soniox"
            let restored = VoiceSettings(defaults: defaults)
            #expect(restored.livePolicy == policy)
            #expect(restored.providerID == "soniox")
        }
    }

    @Test func dictionaryPersistsExactSpellingAndRejectsDuplicates() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        #expect(settings.saveTerm("  useEffect ", replacing: nil))
        #expect(!settings.saveTerm("useEffect", replacing: nil))
        #expect(!settings.saveTerm(" ", replacing: nil))
        #expect(settings.saveTerm("getByTestId", replacing: "useEffect"))
        #expect(VoiceSettings(defaults: defaults).terms == ["getByTestId"])
        settings.removeTerm("getByTestId")
        #expect(VoiceSettings(defaults: defaults).terms.isEmpty)
    }
}
