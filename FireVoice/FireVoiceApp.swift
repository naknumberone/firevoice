import SwiftUI

@main
struct FireVoiceApp: App {
    @NSApplicationDelegateAdaptor(VoiceAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Fire Voice", id: "main") {
            FirstLaunchContent(flow: delegate.flow, controller: delegate.controller)
        }.defaultSize(width: 840, height: 570)

        MenuBarExtra("Fire Voice", systemImage: "waveform") {
            Button("Settings…") {
                NSApp.activate(ignoringOtherApps: true)
                delegate.flow.refresh()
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
    lazy var flow = OnboardingFlow(controller: controller)
    private var launched = false
    private var returningFromKeyPrompt = false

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
        launched = true
        flow.refresh()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(frontmostAppChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func frontmostAppChanged(_ notification: Notification) {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
            as? NSRunningApplication,
            app != .current, app.activationPolicy == .regular
        {
            returningFromKeyPrompt = false
        }
        controller.frontmostAppChanged()
    }

    func applicationWillResignActive(_ notification: Notification) {
        guard launched else { return }
        returningFromKeyPrompt = flow.promptingForKey
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard launched else { return }
        flow.refresh(probeKey: !returningFromKeyPrompt)
        returningFromKeyPrompt = false
        controller.refreshKeyboard()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        controller.shutdown()
        controller.trace.record("app.quit")
        controller.trace.log?.flush()
    }
}
