import AppKit
import Carbon.HIToolbox

@MainActor
final class AccessibilityDestination: TextDestination {
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let pid: pid_t
    private let document: String?

    init?() {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
            pid != ProcessInfo.processInfo.processIdentifier
        else { return nil }
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let window = Self.element(app, kAXFocusedWindowAttribute),
            let field = Self.element(app, kAXFocusedUIElementAttribute)
        else { return nil }
        self.window = window
        self.field = field
        document = Self.attribute(window, kAXDocumentAttribute) as? String
    }

    var supportsWriting: Bool { settable(kAXSelectedTextAttribute) }

    func read() -> FieldState? {
        guard !IsSecureEventInputEnabled(),
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
            let activeWindow = Self.element(app, kAXFocusedWindowAttribute),
            CFEqual(activeWindow, window),
            Self.attribute(activeWindow, kAXDocumentAttribute) as? String == document,
            let focused = Self.element(app, kAXFocusedUIElementAttribute), CFEqual(focused, field),
            let role = Self.attribute(field, kAXRoleAttribute) as? String,
            [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
            Self.attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
            Self.attribute(field, kAXEnabledAttribute) as? Bool == true,
            let value = Self.attribute(field, kAXValueAttribute) as? String,
            let raw = Self.attribute(field, kAXSelectedTextRangeAttribute),
            CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        let axRange = unsafeDowncast(raw, to: AXValue.self)
        guard AXValueGetType(axRange) == .cfRange, AXValueGetValue(axRange, .cfRange, &range),
            range.location >= 0, range.length >= 0,
            range.location <= value.utf16.count, range.length <= value.utf16.count - range.location
        else { return nil }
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
        return set(kAXSelectedTextAttribute, edit.replacement as CFString) && read() == edit.after
    }

    var supportsRange: Bool { settable(kAXSelectedTextRangeAttribute) }

    private func set(_ key: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(field, key as CFString, value) == .success
    }

    private func settable(_ key: String) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(field, key as CFString, &writable) == .success
            && writable.boolValue
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else {
            return nil
        }
        return result
    }

    private static func element(_ parent: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(parent, name), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}
