import SwiftUI

@main
struct FireVoiceApp: App {
    @NSApplicationDelegateAdaptor(VoiceAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Fire Voice", id: "main") {
            SettingsView(settings: delegate.controller.settings, controller: delegate.controller)
        }.defaultSize(width: 720, height: 540)

        MenuBarExtra("Fire Voice", systemImage: "waveform") {
            Button("Settings…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
            Button("Copy Last Transcript") {
                let text = delegate.controller.recoverableText
                if !text.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            Divider()
            Button("Quit Fire Voice") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}

@MainActor
final class VoiceAppDelegate: NSObject, NSApplicationDelegate {
    let controller = DictationController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.refreshKeyboard()
    }

    func applicationDidBecomeActive(_ notification: Notification) { controller.refreshKeyboard() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { controller.keyboard.stop() }
}
