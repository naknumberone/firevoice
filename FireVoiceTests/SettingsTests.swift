import Foundation
import Testing

@testable import FireVoice

@MainActor
struct SettingsTests {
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
