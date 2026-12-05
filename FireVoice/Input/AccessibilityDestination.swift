import AppKit
import Carbon.HIToolbox

@MainActor
final class AccessibilityDestination: TextDestination {
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let pid: pid_t
    private let document: String?

    static func prepare(_ application: NSRunningApplication?) {
        guard AXIsProcessTrusted(), let application,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }
        let app = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.15)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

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

    var focusedValue: String? {
        guard !IsSecureEventInputEnabled(),
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
            let activeWindow = Self.element(app, kAXFocusedWindowAttribute),
            CFEqual(activeWindow, window),
            Self.attribute(activeWindow, kAXDocumentAttribute) as? String == document,
            let focused = Self.element(app, kAXFocusedUIElementAttribute), CFEqual(focused, field),
            let role = Self.attribute(field, kAXRoleAttribute) as? String,
            [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
            Self.attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
            Self.attribute(field, kAXEnabledAttribute) as? Bool == true
        else { return nil }
        if let value = Self.attribute(field, kAXValueAttribute) as? String { return value }
        return Self.attribute(field, kAXNumberOfCharactersAttribute) as? Int == 0 ? "" : nil
    }

    func read() -> FieldState? {
        guard let value = focusedValue else { return nil }
        guard let raw = Self.attribute(field, kAXSelectedTextRangeAttribute) else {
            guard value.isEmpty, Self.attribute(field, kAXNumberOfCharactersAttribute) as? Int == 0
            else { return nil }
            return FieldState(value: "", range: NSRange(location: 0, length: 0))
        }
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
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
        return set(kAXSelectedTextAttribute, edit.replacement as CFString)
    }

    func paste(_ text: String, replacing original: FieldState) -> (() -> Void)? {
        guard let item = pasteMenuItem(), read() == original,
            let swap = PasteboardSwap(text)
        else { return nil }
        guard Self.attribute(item, kAXEnabledAttribute) as? Bool == true, read() == original,
            swap.ownsClipboard
        else {
            swap.restore()
            return nil
        }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        guard result == .success || result == .cannotComplete else {
            swap.restore()
            return nil
        }
        return swap.restore
    }

    private func pasteMenuItem() -> AXUIElement? {
        guard let bar = Self.element(app, kAXMenuBarAttribute) else { return nil }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            Self.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        for title in children(bar) {
            guard let menu = children(title).first else { continue }
            let commands = children(menu).filter {
                Self.attribute($0, kAXMenuItemCmdModifiersAttribute) as? Int == 0
            }
            func shortcut(_ item: AXUIElement) -> String? {
                (Self.attribute(item, kAXMenuItemCmdCharAttribute) as? String)?.lowercased()
            }
            if commands.contains(where: { shortcut($0) == "c" }),
                let paste = commands.first(where: { shortcut($0) == "v" })
            {
                return paste
            }
        }
        return nil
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
