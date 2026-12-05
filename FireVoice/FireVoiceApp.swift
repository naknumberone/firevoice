import SwiftUI

@main
struct FireVoiceApp: App {
    @NSApplicationDelegateAdaptor(VoiceAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Fire Voice", id: "main") {
            SettingsView(settings: delegate.controller.settings, controller: delegate.controller)
        }.defaultSize(width: 840, height: 570)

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
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        let current = NSRunningApplication.current
        if let id = current.bundleIdentifier,
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: {
                    $0.processIdentifier != current.processIdentifier && $0.isFinishedLaunching
                        && !$0.isTerminated
                })
        {
            controller.trace.record("app.duplicate")
            existing.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
        controller.trace.record("app.launch")
        controller.startInput()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontmostAppChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func frontmostAppChanged(_ notification: Notification) {
        controller.frontmostAppChanged()
    }

    func applicationDidBecomeActive(_ notification: Notification) { controller.refreshKeyboard() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        controller.shutdown()
        controller.trace.record("app.quit")
        controller.trace.log?.flush()
    }
}
