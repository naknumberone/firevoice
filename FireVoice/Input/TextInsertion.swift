import AppKit
import Carbon.HIToolbox

/// A paste is addressed to the app that was active when the shortcut was pressed.
/// Editors that expose a focused window also get a window identity check.
@MainActor
struct TextInsertion {
    /// Reads the clipboard ahead of the paste, while the transcript is still on its way.
    let prepare: () -> Void
    let paste: (String) async -> Bool

    init(prepare: @escaping () -> Void = {}, paste: @escaping (String) async -> Bool) {
        self.prepare = prepare
        self.paste = paste
    }

    static func capture() throws -> Self? {
        guard let app = NSWorkspace.shared.frontmostApplication, app != .current else { return nil }
        let pid = app.processIdentifier
        let target = AXUIElementCreateApplication(pid)
        guard !secureField(in: target) else {
            throw SourcedFailure(
                "Text insertion", DictationError("Dictation is unavailable in a secure field."))
        }
        let window = attribute(target, kAXFocusedWindowAttribute)
        var clipboard: ClipboardSnapshot?
        return Self(
            prepare: { clipboard = ClipboardSnapshot() },
            paste: { text in
                await submit(text, to: pid, prepared: clipboard) {
                    guard !app.isTerminated, NSWorkspace.shared.frontmostApplication == app,
                        !IsSecureEventInputEnabled()
                    else { return false }
                    if let window {
                        guard let focused = attribute(target, kAXFocusedWindowAttribute),
                            CFEqual(window, focused)
                        else { return false }
                    }
                    return !secureField(in: target)
                }
            })
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success
        else { return nil }
        return value
    }

    private static func secureField(in app: AXUIElement) -> Bool {
        guard let focus = attribute(app, kAXFocusedUIElementAttribute),
            CFGetTypeID(focus) == AXUIElementGetTypeID()
        else { return false }
        let element = unsafeDowncast(focus, to: AXUIElement.self)
        return attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
    }

    static func submit(
        _ text: String, to pid: pid_t, board: NSPasteboard = .general,
        prepared: ClipboardSnapshot? = nil,
        post: (CGEvent, pid_t) -> Void = { $0.postToPid($1) },
        isCurrent: () -> Bool
    ) async -> Bool {
        guard !text.allSatisfy(\.isWhitespace), !Task.isCancelled, isCurrent(),
            let source = CGEventSource(stateID: .privateState),
            let keyDown = CGEvent(
                keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
            let keyUp = CGEvent(
                keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false),
            let swap = await PasteboardSwap(
                text, board: board, prepared: prepared, canReplace: isCurrent)
        else { return false }
        guard !Task.isCancelled, isCurrent(), swap.ownsClipboard else {
            swap.restore()
            return false
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        post(keyDown, pid)
        post(keyUp, pid)
        swap.restoreAfterPaste()
        return true
    }
}
