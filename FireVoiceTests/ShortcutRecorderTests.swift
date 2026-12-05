import AppKit
import Carbon.HIToolbox
import Testing

@testable import FireVoice

@MainActor
struct ShortcutRecorderTests {
    @Test func firstChordAfterOpeningIsDeliveredToTheRecorder() throws {
        var saved: ActivationBinding?
        let session = ShortcutRecorderController { saved = $0 }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 45),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = session.view
        session.viewDidAppear()
        defer { session.viewWillDisappear() }
        let flags: NSEvent.ModifierFlags = [.control, .shift, .option, .command]
        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "d", charactersIgnoringModifiers: "D", isARepeat: false,
                keyCode: UInt16(kVK_ANSI_D)))
        NSApp.sendEvent(event)
        guard case .shortcut(let code, let modifiers, _) = saved else {
            Issue.record("The first chord was not saved")
            return
        }
        #expect(code == UInt16(kVK_ANSI_D))
        #expect(modifiers == UInt64(flags.rawValue))
    }

    @Test func openingSheetFocusesRecorderWithoutAnotherClick() throws {
        let session = ShortcutRecorderController { _ in }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 45),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = session.view
        session.viewDidAppear()
        defer { session.viewWillDisappear() }
        let field = try #require(session.view as? NSSearchField)
        let responder = try #require(window.firstResponder)
        #expect(responder === field || responder === field.currentEditor())
    }

    @Test(arguments: [kVK_Option, kVK_RightOption])
    func tappingOnlyOneOptionRecordsItsPhysicalSide(_ code: Int) throws {
        var recorded: [ActivationBinding] = []
        let session = ShortcutRecorderController { recorded.append($0) }
        session.observe(try key(.flagsChanged, code, .option))
        session.observe(try key(.flagsChanged, code, []))
        #expect(recorded == [code == kVK_Option ? .leftOption : .rightOption])
    }

    @Test func standaloneModifiersRecordOnReleaseAndSurviveReload() throws {
        func check(_ code: Int, _ flags: NSEvent.ModifierFlags, _ expected: ActivationBinding)
            throws
        {
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = VoiceSettings(defaults: defaults)
            let session = ShortcutRecorderController { settings.binding = $0 }
            session.observe(try key(.flagsChanged, code, flags))
            #expect(settings.binding == .leftOption)
            session.observe(try key(.flagsChanged, code, []))
            #expect(VoiceSettings(defaults: defaults).binding == expected)
        }
        try check(kVK_Function, .function, .function)
        try check(kVK_Command, .command, .leftCommand)
        try check(kVK_RightCommand, .command, .rightCommand)
        try check(kVK_Control, .control, .leftControl)
        try check(kVK_RightControl, .control, .rightControl)
    }

    @Test func globeEventsAreConsumedByTheActiveRecorderBeforeTextInput() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        settings.recordingBinding = true
        let session = ShortcutRecorderController(settings: settings) { settings.binding = $0 }
        let window = RecorderWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 45),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = session.view
        session.viewDidAppear()
        defer { session.viewWillDisappear() }
        let monitor = ActivationMonitor(
            settings: settings, secureInput: { false }, canDismiss: { false },
            onAction: { _ in Issue.record("Dictation started while recording a shortcut") })
        let press = try #require(key(.flagsChanged, kVK_Function, .function).cgEvent)
        let release = try #require(key(.flagsChanged, kVK_Function, []).cgEvent)
        #expect(!monitor.consume(.flagsChanged, press))
        window.receivesKeyboardInput = true
        #expect(monitor.consume(.flagsChanged, press))
        #expect(monitor.consume(.flagsChanged, release))
        #expect(settings.binding == .function)
    }

    @Test func optionInAChordIsNotRecordedAsBareOption() throws {
        var recorded: [ActivationBinding] = []
        let session = ShortcutRecorderController { recorded.append($0) }
        session.observe(try key(.flagsChanged, kVK_Option, .option))
        session.observe(try key(.keyDown, kVK_ANSI_D, .option))
        session.observe(try key(.flagsChanged, kVK_Option, []))
        #expect(recorded.isEmpty)
    }

    private func key(
        _ type: NSEvent.EventType, _ code: Int, _ flags: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: UInt16(code)))
    }
}

private final class RecorderWindow: NSWindow {
    var receivesKeyboardInput = false
    override var isKeyWindow: Bool { receivesKeyboardInput }
}
