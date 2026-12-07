import SwiftUI

@main
struct FireVoiceApp: App {
    @NSApplicationDelegateAdaptor(VoiceAppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Fire Voice", id: "main") {
            if !VoiceAppDelegate.isTestHost {
                FirstLaunchContent(flow: delegate.flow, controller: delegate.controller)
            }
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
    static let isTestHost =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    lazy var controller = DictationController(
        errors: .production(), cleanupDirectory: SonioxCleanup.defaultDirectory)
    lazy var flow = OnboardingFlow(controller: controller)
    private var launched = false
    private var returningFromKeyPrompt = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isTestHost else { return }
        let current = NSRunningApplication.current
        if let id = current.bundleIdentifier,
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first(where: {
                    $0.processIdentifier != current.processIdentifier && $0.isFinishedLaunching
                        && !$0.isTerminated
                })
        {
            DictationTrace.app.record("app.duplicate", level: .info)
            existing.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
        DictationTrace.app.record("app.launch", level: .default)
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
        guard !Self.isTestHost else { return }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        controller.shutdown()
        DictationTrace.app.record("app.quit", level: .info)
    }
}
