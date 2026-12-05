import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import Testing

@testable import FireVoice

@MainActor
struct ActivationMonitorTests {
    @Test func protectedInputPassesThroughAndInvalidatesQueuedActivation() async throws {
        let input = try Fixture()
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        input.secure = true
        await input.drain()
        #expect(!input.actions.contains(.arm))
        input.panelVisible = true
        #expect(try !input.key(kVK_Escape, .keyDown, [], at: 0.1, canSuppress: true))
        input.settings.binding = .shortcut(
            code: UInt16(kVK_ANSI_D),
            modifiers: CGEventFlags.maskControl.rawValue, label: "⌃D")
        #expect(try !input.key(kVK_ANSI_D, .keyDown, .maskControl, at: 0.2, canSuppress: true))
        _ = try input.key(kVK_ANSI_D, .keyUp, [], at: 0.3, canSuppress: true)
        input.secure = false
        _ = try input.key(kVK_ANSI_D, .keyDown, .maskControl, at: 1, canSuppress: true)
        await input.drain()
        #expect(input.actions.filter { $0 == .arm }.count == 1)
    }

    @Test(arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
    func disabledTapInvalidatesPendingActionsAndReturnsBeforeCleanup(_ type: CGEventType)
        async throws
    {
        let input = try Fixture()
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        let event = try #require(CGEvent(source: nil))
        #expect(!input.input.consume(type, event, canSuppress: true))
        #expect(input.actions.isEmpty)
        await input.drain()
        #expect(input.actions == [.dismiss])
    }

    @Test func listenerRetriesAfterPermissionGrantAndKeepsWorkingDuringUpgrade() {
        var attempts: [CGEventTapOptions] = []
        var mode = ActivationMonitor.Mode.unavailable
        mode = mode.connect(accessibility: false, inputMonitoring: false) { option in
            attempts.append(option)
            return true
        }
        #expect(mode == .unavailable)
        #expect(attempts.isEmpty)
        mode = mode.connect(accessibility: false, inputMonitoring: true) { option in
            attempts.append(option)
            return option == .listenOnly
        }
        #expect(attempts == [.defaultTap, .listenOnly])
        #expect(mode == .listenOnly)
        attempts.removeAll()
        mode = mode.connect(accessibility: true, inputMonitoring: true) { option in
            attempts.append(option)
            return false
        }
        #expect(attempts == [.defaultTap])
        #expect(mode == .listenOnly)
        mode = mode.connect(accessibility: true, inputMonitoring: true) { $0 == .defaultTap }
        #expect(mode == .active)
        mode = mode.connect(accessibility: true, inputMonitoring: true) { _ in
            Issue.record("Reinstalled a working event tap")
            return false
        }
        #expect(mode == .active)
    }

    @Test func failedAttachmentIsReportedEvenWhenPermissionIsGranted() {
        let mode = ActivationMonitor.Mode.unavailable.connect(
            accessibility: true, inputMonitoring: true
        ) { _ in false }
        #expect(mode == .unavailable)
    }

    @Test func leftOptionWithOnlyGenericFlagsSupportsHoldAndDoubleTap() async throws {
        let input = try Fixture()
        let option = CGEventFlags.maskAlternate.rawValue
        try input.flag(kVK_RightOption, option, at: 0)
        try input.flag(kVK_RightOption, 0, at: 0.1)
        try input.flag(kVK_Option, option, at: 1)
        try input.flag(kVK_Option, 0, at: 1.6)
        try input.flag(kVK_Option, option, at: 2)
        try input.flag(kVK_Option, 0, at: 2.05)
        try input.flag(kVK_Option, option, at: 2.15)
        try input.flag(kVK_Option, 0, at: 2.2)
        await input.drain()
        #expect(input.actions == [.arm, .hold, .finish, .arm, .handsFree])
    }

    @Test(arguments: [false, true])
    func recordedShortcutRespondsToPressAndRelease(canSuppress: Bool) async throws {
        let input = try Fixture()
        let modifiers = CGEventFlags([.maskShift, .maskControl])
        input.settings.binding = .shortcut(
            code: UInt16(kVK_ANSI_D), modifiers: modifiers.rawValue, label: "⌃⇧D")
        #expect(
            try input.key(kVK_ANSI_D, .keyDown, modifiers, at: 0, canSuppress: canSuppress)
                == canSuppress)
        #expect(
            try input.key(kVK_ANSI_D, .keyDown, modifiers, at: 0.5, canSuppress: canSuppress)
                == canSuppress)
        #expect(
            try input.key(kVK_ANSI_D, .keyUp, [], at: 0.65, canSuppress: canSuppress) == canSuppress
        )
        await input.drain()
        #expect(input.actions == [.arm, .hold, .finish])
    }

    @Test func heldShortcutCannotRestartAfterReset() async throws {
        let input = try Fixture()
        let key = kVK_ANSI_D
        input.settings.binding = .shortcut(
            code: UInt16(key), modifiers: CGEventFlags.maskControl.rawValue, label: "⌃D")
        #expect(try input.key(key, .keyDown, .maskControl, at: 0, canSuppress: true))
        await input.drain()
        input.input.reset()
        #expect(
            try input.key(key, .keyDown, .maskControl, at: 0.3, canSuppress: true, repeatKey: true))
        _ = try input.key(key, .keyUp, [], at: 0.4, canSuppress: true)
        await input.drain()
        #expect(input.actions == [.arm, .cancel])
        #expect(try input.key(key, .keyDown, .maskControl, at: 0.5, canSuppress: true))
        await input.drain()
        #expect(input.actions == [.arm, .cancel, .arm])
    }

    @Test func delayedKeyEventsUsePhysicalHoldDuration() async throws {
        let input = try Fixture()
        let left = UInt64(NX_DEVICELALTKEYMASK)
        try input.flag(kVK_Option, left, at: 0)
        try input.flag(kVK_Option, 0, at: 0.6)
        await input.drain()
        #expect(input.actions == [.arm, .hold, .finish])
    }

    @Test func onlyConfiguredSideActivatesAndSharedFlagCannotHideRelease() async throws {
        let input = try Fixture()
        let right = UInt64(NX_DEVICERALTKEYMASK)
        let both = right | UInt64(NX_DEVICELALTKEYMASK)
        try input.flag(kVK_RightOption, right, at: 0)
        try input.flag(kVK_Option, both, at: 0.1)
        try input.flag(kVK_Option, right, at: 0.7)
        try input.flag(kVK_RightOption, 0, at: 0.8)
        await input.drain()
        #expect(input.actions == [.arm, .hold, .finish])
    }

    @Test(arguments: [true, false])
    func spaceIsConsumedOnlyDuringAnActiveHold(canSuppress: Bool) async throws {
        let input = try Fixture()
        let left = UInt64(NX_DEVICELALTKEYMASK)
        try input.flag(kVK_Option, left, at: 0)
        #expect(try !input.space(.keyDown, at: 0.05, canSuppress: canSuppress))
        try input.flag(kVK_Option, 0, at: 0.1)
        try input.flag(kVK_Option, left, at: 1)
        #expect(try input.space(.keyDown, at: 1.5, canSuppress: canSuppress) == canSuppress)
        #expect(try input.space(.keyDown, at: 1.6, canSuppress: canSuppress) == canSuppress)
        #expect(try input.space(.keyUp, at: 1.7, canSuppress: canSuppress) == canSuppress)
        await input.drain()
        #expect(input.actions.contains(.handsFree) == canSuppress)
    }

    @Test(arguments: [true, false])
    func escapeDismissesOnlyTheVisiblePanel(canSuppress: Bool) async throws {
        let input = try Fixture()
        #expect(try !input.key(kVK_Escape, .keyDown, [], at: 0, canSuppress: canSuppress))
        input.panelVisible = true
        #expect(try !input.key(kVK_Escape, .keyDown, .maskCommand, at: 1, canSuppress: canSuppress))
        input.settings.recordingBinding = true
        #expect(try !input.key(kVK_Escape, .keyDown, [], at: 2, canSuppress: canSuppress))
        input.settings.recordingBinding = false
        #expect(
            try input.key(kVK_Escape, .keyDown, [], at: 3, canSuppress: canSuppress) == canSuppress)
        input.panelVisible = false
        #expect(
            try input.key(kVK_Escape, .keyDown, [], at: 3.1, canSuppress: canSuppress)
                == canSuppress)
        #expect(
            try input.key(kVK_Escape, .keyUp, [], at: 3.2, canSuppress: canSuppress) == canSuppress)
        await input.drain()
        #expect(input.actions == [.dismiss])
    }

    @Test func escapeDuringHeldOptionPreventsFinishOnRelease() async throws {
        let input = try Fixture()
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        await input.drain()
        input.panelVisible = true
        #expect(try input.key(kVK_Escape, .keyDown, .maskAlternate, at: 0.4, canSuppress: true))
        try input.flag(kVK_Option, 0, at: 0.5)
        await input.drain()
        #expect(input.actions.last == .dismiss)
        #expect(!input.actions.contains(.finish))
    }

    @Test func alternateSidesDoNotFormDoubleTap() async throws {
        let input = try Fixture()
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        try input.flag(kVK_Option, 0, at: 0.04)
        try input.flag(kVK_RightOption, UInt64(NX_DEVICERALTKEYMASK), at: 0.08)
        try input.flag(kVK_RightOption, 0, at: 0.12)
        await input.drain()
        #expect(input.actions == [.arm, .cancel])
    }

    @Test func rightOptionBindingIgnoresLeftAndAcceptsRight() async throws {
        let input = try Fixture()
        input.settings.binding = .rightOption
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        try input.flag(kVK_Option, 0, at: 0.4)
        try input.flag(kVK_RightOption, UInt64(NX_DEVICERALTKEYMASK), at: 1)
        try input.flag(kVK_RightOption, 0, at: 1.4)
        await input.drain()
        #expect(input.actions == [.arm, .hold, .finish])
    }
}

@MainActor
private final class Fixture {
    let settings: VoiceSettings
    let origin = ProcessInfo.processInfo.systemUptime
    var actions: [ActivationGesture.Action] = []
    var panelVisible = false
    var secure = false
    lazy var input = ActivationMonitor(
        settings: settings, secureInput: { [weak self] in self?.secure ?? true },
        canDismiss: { [weak self] in self?.panelVisible == true },
        onAction: { [weak self] in self?.actions.append($0) })

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        settings = VoiceSettings(defaults: defaults)
    }

    func flag(_ key: Int, _ bits: UInt64, at seconds: Double) throws {
        let event = try #require(
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: bits != 0))
        event.type = .flagsChanged
        event.flags = CGEventFlags(
            rawValue: bits | (bits == 0 ? 0 : CGEventFlags.maskAlternate.rawValue))
        event.timestamp = UInt64((origin + seconds) * 1e9)
        _ = input.consume(.flagsChanged, event, canSuppress: true)
    }

    func space(_ type: CGEventType, at seconds: Double, canSuppress: Bool) throws -> Bool {
        try key(kVK_Space, type, [], at: seconds, canSuppress: canSuppress)
    }

    func key(
        _ key: Int, _ type: CGEventType, _ flags: CGEventFlags, at seconds: Double,
        canSuppress: Bool, repeatKey: Bool = false
    ) throws -> Bool {
        let event = try #require(
            CGEvent(
                keyboardEventSource: nil, virtualKey: CGKeyCode(key),
                keyDown: type == .keyDown))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
        event.flags = flags
        event.timestamp = UInt64((origin + seconds) * 1e9)
        return input.consume(type, event, canSuppress: canSuppress)
    }

    func drain() async {
        await withCheckedContinuation { wait in DispatchQueue.main.async { wait.resume() } }
    }
}
