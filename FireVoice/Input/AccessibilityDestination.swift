import AppKit
import Carbon.HIToolbox

@MainActor
final class AccessibilityDestination: TextDestination {
    private let trace: DictationTrace
    private let app: AXUIElement
    private let window: AXUIElement
    private let field: AXUIElement
    private let pid: pid_t
    private let document: AXTextAttribute
    private static let textRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    static func needsManualAccessibility(enabled: Bool?, focusedRole: @autoclosure () -> String?)
        -> Bool
    {
        guard enabled == false else { return false }
        return !textRoles.contains(focusedRole() ?? "")
    }

    static func prepare(_ application: NSRunningApplication?) {
        guard AXIsProcessTrusted(), let application,
            application.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return }
        let app = AXUIElementCreateApplication(application.processIdentifier)
        let key = "AXManualAccessibility"
        func focusedRole() -> String? {
            guard let field = element(app, kAXFocusedUIElementAttribute) else { return nil }
            return attribute(field, kAXRoleAttribute) as? String
        }
        guard
            needsManualAccessibility(
                enabled: attribute(app, key) as? Bool, focusedRole: focusedRole())
        else { return }
        AXUIElementSetAttributeValue(app, key as CFString, kCFBooleanTrue)
    }

    init?(trace: DictationTrace) {
        self.trace = trace
        guard AXIsProcessTrusted() else {
            trace.record("ax.untrusted")
            return nil
        }
        guard !IsSecureEventInputEnabled() else {
            trace.record("ax.secureInput")
            return nil
        }
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            trace.record("ax.noFrontmostApp")
            return nil
        }
        let pid = frontmost.processIdentifier
        trace.record("ax.capture app=\(frontmost.bundleIdentifier ?? "unknown") pid=\(pid)")
        guard pid != ProcessInfo.processInfo.processIdentifier else {
            trace.record("ax.ownAppFocused")
            return nil
        }
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        guard let window = Self.element(app, kAXFocusedWindowAttribute, trace: trace),
            let field = Self.element(app, kAXFocusedUIElementAttribute, trace: trace)
        else { return nil }
        self.window = window
        self.field = field
        guard let document = Self.optionalText(window, kAXDocumentAttribute) else {
            trace.record("ax.documentUnavailable")
            return nil
        }
        self.document = document
    }

    private lazy var pasteItem: AXUIElement? = {
        let item = Self.pasteMenuItem(in: app)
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
            guard let role = Self.attribute(node, kAXRoleAttribute) as? String, role != "AXWebArea"
            else { break }
            ancestor = Self.element(node, kAXParentAttribute)
        }
        return false
    }()

    var supportsWriting: Bool { settable(kAXSelectedTextAttribute) }

    var focusedValue: String? {
        guard !IsSecureEventInputEnabled() else { return rejected("secureInput") }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return rejected("appChanged")
        }
        guard let activeWindow = Self.element(app, kAXFocusedWindowAttribute, trace: trace) else {
            return nil
        }
        guard CFEqual(activeWindow, window) else { return rejected("windowChanged") }
        guard Self.optionalText(activeWindow, kAXDocumentAttribute) == document else {
            return rejected("documentChanged")
        }
        guard let focused = Self.element(app, kAXFocusedUIElementAttribute, trace: trace) else {
            return nil
        }
        guard CFEqual(focused, field) else { return rejected("focusChanged") }
        guard let role = Self.attribute(field, kAXRoleAttribute, trace: trace) as? String else {
            return nil
        }
        guard Self.textRoles.contains(role) else {
            return rejected("unsupportedRole role=" + role)
        }
        guard let subrole = Self.optionalText(field, kAXSubroleAttribute) else {
            return rejected("subroleUnavailable")
        }
        guard subrole != .text(kAXSecureTextFieldSubrole) else {
            return rejected("secureField")
        }
        guard Self.attribute(field, kAXEnabledAttribute, trace: trace) as? Bool == true else {
            return rejected("notEnabled")
        }
        if let value = Self.attribute(field, kAXValueAttribute) as? String { return value }
        return Self.attribute(field, kAXNumberOfCharactersAttribute) as? Int == 0
            ? "" : rejected("valueUnavailable")
    }

    private func rejected(_ reason: String) -> String? {
        trace.record("ax." + reason)
        return nil
    }

    func read() -> FieldState? {
        guard let value = focusedValue else { return nil }
        guard let raw = Self.attribute(field, kAXSelectedTextRangeAttribute, trace: trace) else {
            guard value.isEmpty, Self.attribute(field, kAXNumberOfCharactersAttribute) as? Int == 0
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

    func paste(_ text: String, replacing original: FieldState) -> (() -> Void)? {
        guard let item = pasteItem else {
            trace.record("paste.commandMissing")
            return nil
        }
        return Self.submitPaste(text, using: item, trace: trace) { read() == original }
    }

    private static func optionalText(_ element: AXUIElement, _ name: String) -> AXTextAttribute? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return AXTextAttribute(status: status, value: value)
    }

    private func set(_ key: String, _ value: CFTypeRef) -> Bool {
        let status = AXUIElementSetAttributeValue(field, key as CFString, value)
        trace.record("ax.write attribute=\(key) status=\(status.rawValue)")
        return status == .success
    }

    private func settable(_ key: String) -> Bool {
        var writable = DarwinBoolean(false)
        let status = AXUIElementIsAttributeSettable(field, key as CFString, &writable)
        if status != .success {
            trace.record("ax.settable attribute=\(key) status=\(status.rawValue)")
        }
        return status == .success && writable.boolValue
    }

    private static func attribute(
        _ element: AXUIElement, _ name: String, trace: DictationTrace? = nil
    ) -> CFTypeRef? {
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &result)
        guard status == .success else {
            trace?.record("ax.read attribute=\(name) status=\(status.rawValue)")
            return nil
        }
        return result
    }

    private static func element(_ parent: AXUIElement, _ name: String, trace: DictationTrace? = nil)
        -> AXUIElement?
    {
        guard let value = attribute(parent, name, trace: trace),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
}

extension AccessibilityDestination {
    static func submitPaste(
        _ text: String, using item: AXUIElement, board: NSPasteboard = .general,
        trace: DictationTrace, targetIsCurrent: () -> Bool
    ) -> (() -> Void)? {
        guard targetIsCurrent() else {
            trace.record("paste.editorChanged")
            return nil
        }
        guard let swap = PasteboardSwap(text, board: board) else {
            trace.record("paste.clipboardUnavailable")
            return nil
        }
        guard Self.attribute(item, kAXEnabledAttribute) as? Bool == true else {
            trace.record("paste.commandDisabled")
            swap.restore()
            return nil
        }
        guard targetIsCurrent(), swap.ownsClipboard else {
            trace.record("paste.editorOrClipboardChanged")
            swap.restore()
            return nil
        }
        let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
        trace.record("paste.command status=\(result.rawValue)")
        guard result == .success || result == .cannotComplete else {
            swap.restore()
            return nil
        }
        return swap.restore
    }

    static func pasteMenuItem(in app: AXUIElement) -> AXUIElement? {
        guard let bar = Self.element(app, kAXMenuBarAttribute) else { return nil }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            Self.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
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
