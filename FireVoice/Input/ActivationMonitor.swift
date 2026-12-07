import AppKit
import Carbon.HIToolbox

@MainActor
final class ActivationMonitor {
    enum Mode {
        case unavailable, active

        func connect(accessibility: Bool, attach: () -> Bool) -> Self {
            guard accessibility else { return .unavailable }
            return self == .active || attach() ? .active : .unavailable
        }
    }

    private static let modifierMask = CGEventFlags([
        .maskCommand, .maskShift, .maskAlternate, .maskControl
    ]).rawValue
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var gesture = ActivationGesture()
    private var timer: Task<Void, Never>?
    private var generation = 0
    private var down = false
    private var hiddenKeys: Set<UInt16> = []
    private let settings: VoiceSettings
    private let trace: DictationTrace
    private let secureInput: () -> Bool
    private var protectedInput = false
    private let canDismiss: () -> Bool
    private let onTimeout: () -> Void
    private let onInstallFailure: () -> Void
    private var reportedInstallFailure = false
    private let onAction: (ActivationGesture.Action) -> Void

    init(
        settings: VoiceSettings, trace: DictationTrace = .standard,
        secureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        canDismiss: @escaping () -> Bool,
        onTimeout: @escaping () -> Void = {},
        onInstallFailure: @escaping () -> Void = {},
        onAction: @escaping (ActivationGesture.Action) -> Void
    ) {
        self.secureInput = secureInput
        self.trace = trace
        self.settings = settings
        self.canDismiss = canDismiss
        self.onTimeout = onTimeout
        self.onInstallFailure = onInstallFailure
        self.onAction = onAction
    }

    var mode: Mode {
        guard let tap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) else {
            return .unavailable
        }
        return .active
    }

    func install() -> Mode {
        install(accessibility: AXIsProcessTrusted(), attach: attach)
    }

    func install(accessibility: Bool, attach: () -> Bool) -> Mode {
        let previous = mode
        let next = previous.connect(accessibility: accessibility, attach: attach)
        if next == .unavailable, tap != nil { stop() }
        let failed = accessibility && next == .unavailable
        if failed, !reportedInstallFailure {
            trace.record("shortcut.installFailed")
            onInstallFailure()
        }
        reportedInstallFailure = failed
        if previous != next {
            trace.record(next == .active ? "shortcut.active" : "shortcut.unavailable")
        }
        return next
    }

    private func attach() -> Bool {
        let mask: CGEventMask = [CGEventType.flagsChanged, .keyDown, .keyUp].reduce(0) {
            $0 | (1 << $1.rawValue)
        }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let consumed = MainActor.assumeIsolated {
                let owner = Unmanaged<ActivationMonitor>.fromOpaque(context).takeUnretainedValue()
                return owner.consume(type, event)
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        guard
            let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        guard let newSource = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), newSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard CGEvent.tapIsEnabled(tap: port) else {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), newSource, .commonModes)
            CFMachPortInvalidate(port)
            return false
        }
        if tap != nil { stop() }
        tap = port
        source = newSource
        return true
    }

    func stop() {
        reset()
        reportedInstallFailure = false
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
    }

    func reset() {
        clearGesture()
        onAction(.cancel)
    }

    private func clearGesture() {
        generation &+= 1
        timer?.cancel()
        gesture = ActivationGesture()
        down = false
        hiddenKeys.removeAll()
    }

}

extension ActivationMonitor {
    func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            handleDisabledTap(type) { [weak self] in
                guard let tap = self?.tap, CFMachPortIsValid(tap), AXIsProcessTrusted() else {
                    return
                }
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }
        guard acceptsInput() else { return false }
        if settings.recordingBinding {
            return settings.captureRecordingEvent?(type, event) ?? false
        }
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp, hiddenKeys.remove(code) != nil {
            return true
        }
        if hiddenKeys.contains(code) { return true }
        if code == kVK_Escape, type == .keyDown,
            event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
            isDismissGesture(event.flags), canDismiss()
        {
            generation &+= 1
            timer?.cancel()
            gesture = ActivationGesture()
            hiddenKeys.insert(code)
            // Revoke the active dictation before a queued transcript can reach the editor.
            onAction(.dismiss)
            return true
        }
        if let consumed = activation(type, event, code) {
            return consumed
        }
        if type == .keyDown, down, code == kVK_Space,
            process(.space, at: Double(event.timestamp) / 1e9).contains(.handsFree)
        {
            hiddenKeys.insert(code)
            return true
        }
        if type == .keyDown || type == .flagsChanged {
            process(.chord, at: Double(event.timestamp) / 1e9)
        }
        return false
    }

    func handleDisabledTap(_ type: CGEventType, reenable: @escaping () -> Void) {
        trace.record(type == .tapDisabledByTimeout ? "shortcut.timeout" : "shortcut.disabledByUser")
        clearGesture()
        let epoch = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == epoch else { return }
            let timedOut = type == .tapDisabledByTimeout
            if timedOut { onTimeout() }
            onAction(.dismiss)
            if timedOut, generation == epoch { reenable() }
        }
    }

    private func acceptsInput() -> Bool {
        guard secureInput() else {
            protectedInput = false
            return true
        }
        if !protectedInput {
            protectedInput = true
            clearGesture()
            enqueue([.dismiss])
        }
        return false
    }

    private func enqueue(_ actions: [ActivationGesture.Action]) {
        let epoch = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == epoch else { return }
            if actions != [.dismiss], !acceptsInput() { return }
            actions.forEach(onAction)
        }
    }

    private func isDismissGesture(_ flags: CGEventFlags) -> Bool {
        let modifiers = flags.rawValue & Self.modifierMask
        if flags.isDisjoint(with: ActivationModifier.flags) { return true }
        guard down else { return false }
        if case .shortcut(_, let required, _) = settings.binding {
            return modifiers == required
        }
        let modifier = ActivationModifier.all.first { $0.binding == settings.binding }
        return modifier?.isAlone(in: flags) == true
    }

    private func activation(
        _ type: CGEventType, _ event: CGEvent, _ code: UInt16
    ) -> Bool? {
        if case .shortcut(let key, let modifiers, _) = settings.binding {
            if type == .flagsChanged { return false }
            guard code == key else { return nil }
            if type == .keyUp, down {
                down = false
                process(.release, at: Double(event.timestamp) / 1e9)
                return true
            }
            if type == .keyDown, down || event.flags.rawValue & Self.modifierMask == modifiers {
                if !down, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    down = true
                    process(.down, at: Double(event.timestamp) / 1e9)
                }
                return true
            }
        } else if type == .flagsChanged,
            let modifier = ActivationModifier.all.first(where: { $0.code == code }),
            modifier.binding == settings.binding
        {
            let pressed = modifier.isPressed(in: event.flags, previouslyDown: down)
            trace.record("shortcut.flags previousDown=\(down) pressed=\(pressed)")
            guard down != pressed else { return false }
            if pressed, event.flags.intersection(ActivationModifier.flags) != modifier.flag {
                return nil
            }
            down = pressed
            process(pressed ? .down : .release, at: Double(event.timestamp) / 1e9)
            return modifier.binding == .function
        }
        return nil
    }

    @discardableResult
    private func process(
        _ input: ActivationGesture.Event, at now: Double = ProcessInfo.processInfo.systemUptime
    ) -> [ActivationGesture.Action] {
        if input == .down || input == .release {
            trace.record(input == .down ? "shortcut.down" : "shortcut.release")
        }
        let actions = gesture.handle(input, at: now)
        if !actions.isEmpty { enqueue(actions) }
        timer?.cancel()
        if let deadline = gesture.deadline {
            timer = Task {
                try? await Task.sleep(
                    for: .seconds(max(0, deadline - ProcessInfo.processInfo.systemUptime)))
                if !Task.isCancelled { process(.timer) }
            }
        }
        return actions
    }
}
