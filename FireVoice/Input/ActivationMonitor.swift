import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

@MainActor
final class ActivationMonitor {
    enum Mode {
        case unavailable, listenOnly, active

        func connect(
            accessibility: Bool, inputMonitoring: Bool, attach: (CGEventTapOptions) -> Bool
        ) -> Self {
            guard accessibility || inputMonitoring else { return .unavailable }
            if self == .active { return self }
            if self == .unavailable || accessibility, attach(.defaultTap) { return .active }
            if self == .listenOnly || attach(.listenOnly) { return .listenOnly }
            return .unavailable
        }
    }

    private static let modifierMask = CGEventFlags([
        .maskCommand, .maskShift, .maskAlternate, .maskControl
    ]).rawValue
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activeTap = false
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
    private let onAction: (ActivationGesture.Action) -> Void

    init(
        settings: VoiceSettings, trace: DictationTrace = .standard,
        secureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        canDismiss: @escaping () -> Bool,
        onAction: @escaping (ActivationGesture.Action) -> Void
    ) {
        self.secureInput = secureInput
        self.trace = trace
        self.settings = settings
        self.canDismiss = canDismiss
        self.onAction = onAction
    }

    var mode: Mode {
        guard let tap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) else {
            return .unavailable
        }
        return activeTap ? .active : .listenOnly
    }

    func install() -> Mode {
        let previous = mode
        let next = previous.connect(
            accessibility: AXIsProcessTrusted(), inputMonitoring: CGPreflightListenEventAccess(),
            attach: attach)
        if next == .unavailable, tap != nil { stop() }
        if previous != next { trace.record("shortcut.mode=\(next)") }
        return next
    }

    private func attach(_ options: CGEventTapOptions) -> Bool {
        let mask: CGEventMask = [CGEventType.flagsChanged, .keyDown, .keyUp].reduce(0) {
            $0 | (1 << $1.rawValue)
        }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let consumed = MainActor.assumeIsolated {
                let owner = Unmanaged<ActivationMonitor>.fromOpaque(context).takeUnretainedValue()
                return owner.consume(type, event, canSuppress: owner.activeTap)
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        guard
            let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: options,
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
        activeTap = options == .defaultTap
        return true
    }

    func stop() {
        reset()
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

    func consume(_ type: CGEventType, _ event: CGEvent, canSuppress: Bool) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            trace.record(
                type == .tapDisabledByTimeout ? "shortcut.timeout" : "shortcut.disabledByUser")
            clearGesture()
            enqueue([.dismiss])
            return false
        }
        guard !settings.recordingBinding, acceptsInput() else { return false }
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
            if canSuppress { hiddenKeys.insert(code) }
            enqueue([.dismiss])
            return canSuppress
        }
        if let consumed = activation(type, event, code, canSuppress: canSuppress) {
            return consumed
        }
        if type == .keyDown, down, code == kVK_Space, canSuppress,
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
        if modifiers == 0 { return true }
        guard down else { return false }
        switch settings.binding {
        case .leftOption, .rightOption: return modifiers == CGEventFlags.maskAlternate.rawValue
        case .shortcut(_, let required, _): return modifiers == required
        }
    }

    private func activation(
        _ type: CGEventType, _ event: CGEvent, _ code: UInt16, canSuppress: Bool
    ) -> Bool? {
        switch settings.binding {
        case .leftOption, .rightOption:
            let left = settings.binding == .leftOption
            let key = UInt16(left ? kVK_Option : kVK_RightOption)
            if type == .flagsChanged, code == key {
                let flag = UInt64(left ? NX_DEVICELALTKEYMASK : NX_DEVICERALTKEYMASK)
                let sideFlags = UInt64(NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)
                let pressed =
                    event.flags.rawValue & sideFlags != 0
                    ? event.flags.rawValue & flag != 0
                    : event.flags.contains(.maskAlternate) && !down
                trace.record(
                    "shortcut.flags previousDown=\(down) sideDown=\(event.flags.rawValue & flag != 0)"
                        + " alt=\(event.flags.contains(.maskAlternate))"
                )
                guard down != pressed else { return false }
                down = pressed
                if !pressed
                    || event.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskShift])
                {
                    process(pressed ? .down : .release, at: Double(event.timestamp) / 1e9)
                }
                return false
            }
        case .shortcut(let key, let modifiers, _):
            if type == .flagsChanged { return false }
            guard code == key else { return nil }
            if type == .keyUp, down {
                down = false
                process(.release, at: Double(event.timestamp) / 1e9)
                return canSuppress
            }
            if type == .keyDown, down || event.flags.rawValue & Self.modifierMask == modifiers {
                if !down, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    down = true
                    process(.down, at: Double(event.timestamp) / 1e9)
                }
                return canSuppress
            }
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
