import SnapshotTesting
import SwiftUI
import Testing

@testable import FireVoice

@MainActor
struct SettingsSnapshotTests {
    @Test func dictationWithGlobeKeyAtMinimumWindowSize() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        settings.binding = .function
        let controller = DictationController(settings: settings)
        let size = NSSize(width: 650, height: 420)
        let view = SettingsView(settings: settings, controller: controller, initialPage: .settings)
            .environment(\.colorScheme, .dark)
            .environment(\.locale, Locale(identifier: "en_US"))
            .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame.size = size
        host.layoutSubtreeIfNeeded()
        assertSnapshot(of: host, as: .image, named: "dark")
    }
}
