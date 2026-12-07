import AppKit
import Carbon.HIToolbox

@MainActor
final class AccessibilityDestination: TextDestination {
    private let access: AccessibilityAccess
    private let trace: DictationTrace
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let pid: pid_t
    private let document: AXTextAttribute
    private static let textRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    static func prepare(_ application: NSRunningApplication?) {
        guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(), let application,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }
        let app = AXUIElementCreateApplication(application.processIdentifier)
        let key = "AXManualAccessibility"
        guard AccessibilityAccess().attribute(app, key) as? Bool == false else { return }
        AXUIElementSetAttributeValue(app, key as CFString, kCFBooleanTrue)
    }

    init?(trace: DictationTrace, access: AccessibilityAccess = .init()) {
        self.access = access
        self.trace = trace
        guard access.isTrusted() else {
            trace.record("ax.untrusted")
            return nil
        }
        guard !access.isSecure() else {
            trace.record("ax.secureInput")
            return nil
        }
        guard let pid = access.frontmostPID() else {
            trace.record("ax.noFrontmostApp")
            return nil
        }
        trace.record("ax.capture")
        guard pid != ProcessInfo.processInfo.processIdentifier else {
            trace.record("ax.ownAppFocused")
            return nil
        }
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        guard let window = access.element(app, kAXFocusedWindowAttribute, trace: trace),
            let field = access.element(app, kAXFocusedUIElementAttribute, trace: trace)
        else { return nil }
        self.window = window
        self.field = field
        guard let document = access.optionalText(window, kAXDocumentAttribute) else {
            trace.record("ax.documentUnavailable")
            return nil
        }
        self.document = document
    }

    func isSameField(as other: any TextDestination) -> Bool {
        guard let other = other as? AccessibilityDestination else { return false }
        return pid == other.pid && CFEqual(window, other.window) && document == other.document
            && CFEqual(field, other.field)
    }

    private lazy var pasteItem: AXUIElement? = {
        let item = Self.pasteMenuItem(in: app, access: access)
        if item == nil { trace.record("paste.commandMissing") }
        return item
    }()
    var supportsPaste: Bool { pasteItem != nil }

    private(set) lazy var supportsInlineEdits: Bool = {
        guard supportsWriting, settable(kAXSelectedTextRangeAttribute) else { return false }
        var ancestor: AXUIElement? = field
        var visited = Set<AXUIElement>()
        let deadline = ContinuousClock.now + .milliseconds(500)
        while let node = ancestor, ContinuousClock.now < deadline, visited.insert(node).inserted {
            if CFEqual(node, window) { return true }
            guard let role = access.attribute(node, kAXRoleAttribute) as? String,
                role != "AXWebArea"
            else { break }
            ancestor = access.element(node, kAXParentAttribute)
        }
        return false
    }()

    var supportsWriting: Bool { settable(kAXSelectedTextAttribute) }

    var focusedValue: String? {
        guard !access.isSecure() else { return rejected("secureInput") }
        guard access.frontmostPID() == pid else {
            return rejected("appChanged")
        }
        guard let activeWindow = access.element(app, kAXFocusedWindowAttribute, trace: trace) else {
            return nil
        }
        guard CFEqual(activeWindow, window) else { return rejected("windowChanged") }
        guard access.optionalText(activeWindow, kAXDocumentAttribute) == document else {
            return rejected("documentChanged")
        }
        guard let focused = access.element(app, kAXFocusedUIElementAttribute, trace: trace) else {
            return nil
        }
        guard CFEqual(focused, field) else { return rejected("focusChanged") }
        guard let role = access.attribute(field, kAXRoleAttribute, trace: trace) as? String else {
            return nil
        }
        guard Self.textRoles.contains(role) else {
            return rejected("unsupportedRole")
        }
        guard let subrole = access.optionalText(field, kAXSubroleAttribute) else {
            return rejected("subroleUnavailable")
        }
        guard subrole != .text(kAXSecureTextFieldSubrole) else {
            return rejected("secureField")
        }
        guard access.attribute(field, kAXEnabledAttribute, trace: trace) as? Bool == true else {
            return rejected("notEnabled")
        }
        if let value = access.attribute(field, kAXValueAttribute) as? String { return value }
        return access.attribute(field, kAXNumberOfCharactersAttribute) as? Int == 0
            ? "" : rejected("valueUnavailable")
    }

    private func rejected(_ reason: StaticString) -> String? {
        trace.record("ax.\(reason)")
        return nil
    }

    func read() -> FieldState? {
        guard let value = focusedValue else { return nil }
        guard let raw = access.attribute(field, kAXSelectedTextRangeAttribute, trace: trace) else {
            guard value.isEmpty,
                access.attribute(field, kAXNumberOfCharactersAttribute) as? Int == 0
            else { return nil }
            return FieldState(value: "", range: NSRange(location: 0, length: 0))
        }
        guard CFGetTypeID(raw) == AXValueGetTypeID() else {
            trace.record("ax.rangeTypeInvalid")
            return nil
        }
        var range = CFRange()
        let axRange = unsafeDowncast(raw, to: AXValue.self)
        guard AXValueGetType(axRange) == .cfRange, AXValueGetValue(axRange, .cfRange, &range),
            range.location >= 0, range.length >= 0,
            range.location <= value.utf16.count, range.length <= value.utf16.count - range.location
        else {
            trace.record("ax.invalidRange")
            return nil
        }
        return FieldState(
            value: value, range: NSRange(location: range.location, length: range.length))
    }

    func write(_ edit: FieldEdit, from original: FieldState) -> Bool {
        guard read() == original else { return false }
        if original.range != edit.range {
            var range = CFRange(location: edit.range.location, length: edit.range.length)
            guard settable(kAXSelectedTextRangeAttribute),
                let value = AXValueCreate(.cfRange, &range),
                set(kAXSelectedTextRangeAttribute, value),
                read() == FieldState(value: original.value, range: edit.range)
            else { return false }
        }
        return set(kAXSelectedTextAttribute, edit.replacement as CFString)
    }

    func paste(_ text: String, replacing original: FieldState) async -> (() -> Void)? {
        guard let item = pasteItem else {
            trace.record("paste.commandMissing")
            return nil
        }
        return await Self.submitPaste(text, using: item, trace: trace) { read() == original }
    }

    private func set(_ key: String, _ value: CFTypeRef) -> Bool {
        let status = access.setAttribute(field, key, value)
        trace.record(
            "ax.write attribute=\(Self.diagnosticAttribute(key)) status=\(status.rawValue)")
        return status == .success
    }

    private func settable(_ key: String) -> Bool {
        let (status, writable) = access.isSettable(field, key)
        if status != .success {
            trace.record(
                "ax.settable attribute=\(Self.diagnosticAttribute(key)) status=\(status.rawValue)")
        }
        return status == .success && writable
    }

    fileprivate static func diagnosticAttribute(_ key: String) -> StaticString {
        switch key {
        case kAXFocusedWindowAttribute: "window"
        case kAXFocusedUIElementAttribute: "focus"
        case kAXEnabledAttribute: "enabled"
        case kAXRoleAttribute: "role"
        case kAXSelectedTextAttribute: "selectedText"
        case kAXSelectedTextRangeAttribute: "selectedRange"
        default: "other"
        }
    }

}

extension AccessibilityDestination {
    static func submitPaste(
        _ text: String, using item: AXUIElement, board: NSPasteboard = .general,
        trace: DictationTrace, targetIsCurrent: () -> Bool
    ) async -> (() -> Void)? {
        guard let swap = await PasteboardSwap(text, board: board, canReplace: targetIsCurrent)
        else {
            trace.record("paste.editorOrClipboardUnavailable")
            return nil
        }
        guard AccessibilityAccess().attribute(item, kAXEnabledAttribute) as? Bool == true else {
            trace.record("paste.commandDisabled")
            swap.restore()
            return nil
        }
        guard !Task.isCancelled, targetIsCurrent(), swap.ownsClipboard else {
            trace.record("paste.editorOrClipboardChanged")
            swap.restore()
            return nil
        }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        trace.record("paste.command status=\(result.rawValue)")
        switch result {
        case .actionUnsupported, .illegalArgument, .invalidUIElement, .notImplemented, .apiDisabled:
            swap.restore()
            return nil
        default:
            // AX can return before the editor responds, including on a messaging error.
            return swap.restore
        }
    }

    static func pasteMenuItem(in app: AXUIElement, access: AccessibilityAccess = .init())
        -> AXUIElement?
    {
        guard let bar = access.element(app, kAXMenuBarAttribute) else { return nil }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            access.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        let deadline = ContinuousClock.now + .milliseconds(500)
        for title in children(bar) {
            guard ContinuousClock.now < deadline else { return nil }
            guard let menu = children(title).first else { continue }
            var hasCopy = false
            var paste: AXUIElement?
            for item in children(menu) {
                guard ContinuousClock.now < deadline else { return nil }
                switch commandKey(of: item) {
                case "c": hasCopy = true
                case "v": paste = item
                default: break
                }
                if hasCopy, let paste { return paste }
            }
        }
        return nil
    }

    private static func commandKey(of item: AXUIElement) -> String? {
        let keys = [kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute] as CFArray
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(item, keys, [], &raw) == .success,
            let values = raw as? [Any], values.count == 2, values[1] as? Int == 0
        else { return nil }
        return (values[0] as? String)?.lowercased()
    }
}

@MainActor
struct AccessibilityAccess {
    var isTrusted = { AXIsProcessTrusted() }
    var isSecure = { IsSecureEventInputEnabled() }
    var frontmostPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var copyAttribute: (AXUIElement, String) -> (AXError, CFTypeRef?) = { element, key in
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        return (status, value)
    }
    var setAttribute: (AXUIElement, String, CFTypeRef) -> AXError = { element, key, value in
        AXUIElementSetAttributeValue(element, key as CFString, value)
    }
    var isSettable: (AXUIElement, String) -> (AXError, Bool) = { element, key in
        var writable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(element, key as CFString, &writable)
        return (status, writable.boolValue)
    }

    fileprivate func optionalText(_ element: AXUIElement, _ name: String) -> AXTextAttribute? {
        let (status, value) = copyAttribute(element, name)
        return AXTextAttribute(status: status, value: value)
    }

    fileprivate func attribute(
        _ element: AXUIElement, _ name: String, trace: DictationTrace? = nil
    ) -> CFTypeRef? {
        let (status, result) = copyAttribute(element, name)
        guard status == .success else {
            trace?.record(
                "ax.read attribute=\(AccessibilityDestination.diagnosticAttribute(name)) status=\(status.rawValue)"
            )
            return nil
        }
        return result
    }

    fileprivate func element(_ parent: AXUIElement, _ name: String, trace: DictationTrace? = nil)
        -> AXUIElement?
    {
        guard let value = attribute(parent, name, trace: trace),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}

enum AXTextAttribute: Equatable {
    case absent
    case text(String)

    init?(status: AXError, value: CFTypeRef?) {
        switch status {
        case .noValue, .attributeUnsupported: self = .absent
        case .success:
            guard let text = value as? String else { return nil }
            self = .text(text)
        default: return nil
        }
    }
}
