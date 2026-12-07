import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import Testing

@testable import FireVoice

@MainActor
struct ActivationMonitorTests {
    @Test func protectedInputInvalidatesQueuedActivation() async throws {
        let input = try Fixture()
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        input.secure = true
        await input.drain()
        #expect(!input.actions.contains(.arm))
    }

    @Test func shortcutsPassThroughUntilProtectedInputEnds() async throws {
        let input = try Fixture()
        input.secure = true
        input.panelVisible = true
        #expect(try !input.key(kVK_Escape, .keyDown, [], at: 0.1))
        input.settings.binding = .shortcut(
            code: UInt16(kVK_ANSI_D),
            modifiers: CGEventFlags.maskControl.rawValue, label: "⌃D")
        #expect(try !input.key(kVK_ANSI_D, .keyDown, .maskControl, at: 0.2))
        _ = try input.key(kVK_ANSI_D, .keyUp, [], at: 0.3)
        input.secure = false
        _ = try input.key(kVK_ANSI_D, .keyDown, .maskControl, at: 1)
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
        #expect(!input.input.consume(type, event))
        #expect(input.actions.isEmpty)
        await input.drain()
        #expect(input.actions == [.dismiss])
    }

    @Test func shortcutConnectsAfterAccessibilityIsGranted() {
        var attempts = 0
        func attach() -> Bool {
            attempts += 1
            return true
        }
        let denied = ActivationMonitor.Mode.unavailable.connect(
            accessibility: false, attach: attach)
        #expect(denied == .unavailable && attempts == 0)
        #expect(denied.connect(accessibility: true, attach: attach) == .active)
        #expect(attempts == 1)
    }

    @Test(arguments: [true, false])
    func activeMonitorTracksPermissionWithoutAttachingAgain(accessibility: Bool) {
        let mode = ActivationMonitor.Mode.active.connect(accessibility: accessibility) {
            Issue.record("Tried to reinstall an active monitor")
            return false
        }
        #expect(mode == (accessibility ? .active : .unavailable))
    }

    @Test(arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
    func onlyTimedOutTapsRecoverAfterCleanup(_ type: CGEventType) async throws {
        let input = try Fixture()
        var recovered = false
        input.input.handleDisabledTap(type) {
            #expect(input.actions == [.dismiss])
            recovered = true
        }
        #expect(input.timeouts == 0)
        await input.drain()
        #expect(input.timeouts == (type == .tapDisabledByTimeout ? 1 : 0))
        #expect(recovered == (type == .tapDisabledByTimeout))
    }

    @Test func stoppedMonitorIgnoresQueuedTimeoutRecovery() async throws {
        let input = try Fixture()
        input.input.handleDisabledTap(.tapDisabledByTimeout) {
            Issue.record("Stopped tap was re-enabled")
        }
        input.input.stop()
        await input.drain()
        #expect(input.actions == [.cancel])
    }

    @Test func attachmentFailureReportsOnceUntilRecoveryOrStop() throws {
        let input = try Fixture()
        #expect(input.input.install(accessibility: false) { false } == .unavailable)
        #expect(input.installFailures == 0)
        #expect(input.input.install(accessibility: true) { false } == .unavailable)
        #expect(input.input.install(accessibility: true) { false } == .unavailable)
        #expect(input.installFailures == 1)
        #expect(input.input.install(accessibility: true) { true } == .active)
        #expect(input.input.install(accessibility: true) { false } == .unavailable)
        #expect(input.installFailures == 2)
        input.input.stop()
        #expect(input.installFailures == 2)
        #expect(input.input.install(accessibility: true) { false } == .unavailable)
        #expect(input.installFailures == 3)
    }

    @Test(arguments: [false, true])
    func genericOptionFlagsRespectThePhysicalSide(doubleTap: Bool) async throws {
        let input = try Fixture()
        let option = CGEventFlags.maskAlternate.rawValue
        try input.flag(kVK_RightOption, option, at: 0)
        try input.flag(kVK_RightOption, 0, at: 0.1)
        let times = doubleTap ? [1.0, 1.05, 1.15, 1.2] : [1.0, 1.6]
        for (index, time) in times.enumerated() {
            try input.flag(kVK_Option, index.isMultiple(of: 2) ? option : 0, at: time)
        }
        await input.drain()
        #expect(input.actions == (doubleTap ? [.arm, .handsFree] : [.arm, .hold, .finish]))
    }

    struct ModifierKey {
        let binding: ActivationBinding
        let code: Int
        let flag: CGEventFlags
    }

    @Test(
        arguments: [
            ModifierKey(binding: .function, code: kVK_Function, flag: .maskSecondaryFn),
            ModifierKey(binding: .leftCommand, code: kVK_Command, flag: .maskCommand),
            ModifierKey(binding: .rightCommand, code: kVK_RightCommand, flag: .maskCommand),
            ModifierKey(binding: .leftControl, code: kVK_Control, flag: .maskControl),
            ModifierKey(binding: .rightControl, code: kVK_RightControl, flag: .maskControl)
        ], [false, true])
    func recordedModifierActivates(_ key: ModifierKey, doubleTap: Bool) async throws {
        let input = try Fixture()
        input.settings.binding = key.binding
        let times = doubleTap ? [0.0, 0.1, 0.2, 0.3] : [0.0, 0.5]
        for (index, time) in times.enumerated() {
            let consumed = try input.key(
                key.code, .flagsChanged, index.isMultiple(of: 2) ? key.flag : [], at: time)
            #expect(consumed == (key.binding == .function))
        }
        await input.drain()
        #expect(input.actions == (doubleTap ? [.arm, .handsFree] : [.arm, .hold, .finish]))
    }

    @Test func commandChordPassesThroughAndCancelsDictation() async throws {
        let input = try Fixture()
        input.settings.binding = .rightCommand
        #expect(try !input.key(kVK_RightCommand, .flagsChanged, .maskCommand, at: 0))
        #expect(try !input.key(kVK_ANSI_C, .keyDown, .maskCommand, at: 0.1))
        #expect(try !input.key(kVK_RightCommand, .flagsChanged, [], at: 0.2))
        await input.drain()
        #expect(input.actions == [.arm, .cancel])
    }

    @Test func recordedShortcutRespondsToPressAndRelease() async throws {
        let input = try Fixture()
        let modifiers = CGEventFlags([.maskShift, .maskControl])
        input.settings.binding = .shortcut(
            code: UInt16(kVK_ANSI_D), modifiers: modifiers.rawValue, label: "⌃⇧D")
        #expect(
            try input.key(kVK_ANSI_D, .keyDown, modifiers, at: 0))
        #expect(
            try input.key(kVK_ANSI_D, .keyDown, modifiers, at: 0.5))
        #expect(
            try input.key(kVK_ANSI_D, .keyUp, [], at: 0.65)
        )
        await input.drain()
        #expect(input.actions == [.arm, .hold, .finish])
    }

    @Test func heldShortcutCannotRestartAfterReset() async throws {
        let input = try Fixture()
        let key = kVK_ANSI_D
        input.settings.binding = .shortcut(
            code: UInt16(key), modifiers: CGEventFlags.maskControl.rawValue, label: "⌃D")
        #expect(try input.key(key, .keyDown, .maskControl, at: 0))
        await input.drain()
        input.input.reset()
        #expect(
            try input.key(key, .keyDown, .maskControl, at: 0.3, repeatKey: true))
        _ = try input.key(key, .keyUp, [], at: 0.4)
        await input.drain()
        #expect(input.actions == [.arm, .cancel])
        #expect(try input.key(key, .keyDown, .maskControl, at: 0.5))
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

    @Test func spaceIsConsumedOnlyDuringAnActiveHold() async throws {
        let input = try Fixture()
        let left = UInt64(NX_DEVICELALTKEYMASK)
        try input.flag(kVK_Option, left, at: 0)
        #expect(try !input.space(.keyDown, at: 0.05))
        try input.flag(kVK_Option, 0, at: 0.1)
        try input.flag(kVK_Option, left, at: 1)
        #expect(try input.space(.keyDown, at: 1.5))
        #expect(try input.space(.keyDown, at: 1.6))
        #expect(try input.space(.keyUp, at: 1.7))
        await input.drain()
        #expect(input.actions.contains(.handsFree))
    }

}

extension ActivationMonitorTests {
    enum EscapeContext: CaseIterable { case hidden, capturingShortcut, commandChord }

    @Test(arguments: EscapeContext.allCases)
    func escapePassesThrough(_ context: EscapeContext) async throws {
        let input = try Fixture()
        input.panelVisible = context != .hidden
        input.settings.recordingBinding = context == .capturingShortcut
        let flags: CGEventFlags = context == .commandChord ? .maskCommand : []
        #expect(try !input.key(kVK_Escape, .keyDown, flags, at: 0))
        await input.drain()
        #expect(input.actions.isEmpty)
    }

    @Test func capturedEscapeConsumesRepeatsAndReleaseAfterPanelCloses() async throws {
        let input = try Fixture()
        input.panelVisible = true
        #expect(
            try input.key(kVK_Escape, .keyDown, [], at: 3))
        input.panelVisible = false
        #expect(
            try input.key(kVK_Escape, .keyDown, [], at: 3.1))
        #expect(
            try input.key(kVK_Escape, .keyUp, [], at: 3.2))
        await input.drain()
        #expect(input.actions == [.dismiss])
    }

    @Test func escapeDuringHeldOptionPreventsFinishOnRelease() async throws {
        let input = try Fixture()
        try input.flag(kVK_Option, UInt64(NX_DEVICELALTKEYMASK), at: 0)
        await input.drain()
        input.panelVisible = true
        #expect(try input.key(kVK_Escape, .keyDown, .maskAlternate, at: 0.4))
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
    var timeouts = 0
    var installFailures = 0
    lazy var input = ActivationMonitor(
        settings: settings, secureInput: { [weak self] in self?.secure ?? true },
        canDismiss: { [weak self] in self?.panelVisible == true },
        onTimeout: { [weak self] in self?.timeouts += 1 },
        onInstallFailure: { [weak self] in self?.installFailures += 1 },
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
        _ = input.consume(.flagsChanged, event)
    }

    func space(_ type: CGEventType, at seconds: Double) throws -> Bool {
        try key(kVK_Space, type, [], at: seconds)
    }

    func key(
        _ key: Int, _ type: CGEventType, _ flags: CGEventFlags, at seconds: Double,
        repeatKey: Bool = false
    ) throws -> Bool {
        let event = try #require(
            CGEvent(
                keyboardEventSource: nil, virtualKey: CGKeyCode(key),
                keyDown: type == .keyDown))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
        event.flags = flags
        event.timestamp = UInt64((origin + seconds) * 1e9)
        return input.consume(type, event)
    }

    func drain() async {
        await withCheckedContinuation { wait in DispatchQueue.main.async { wait.resume() } }
    }
}
