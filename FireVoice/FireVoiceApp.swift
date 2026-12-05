import SwiftUI

@main
struct FireVoiceApp: App {
    @StateObject private var settings = VoiceSettings()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Fire Voice", id: "main") {
            SettingsView(settings: settings)
        }.defaultSize(width: 680, height: 460)

        MenuBarExtra("Fire Voice", systemImage: "waveform") {
            Button("Settings…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
            Divider()
            Button("Quit Fire Voice") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}
