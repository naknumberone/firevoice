import Carbon.HIToolbox
import SwiftUI

struct ShortcutRecorder: NSViewRepresentable {
    static let modifierMask = CGEventFlags([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        .rawValue
    let received: (ActivationBinding?) -> Void

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.received = received
        return view
    }

    func updateNSView(_ nsView: Surface, context: Context) {}

    final class Surface: NSView {
        var received: ((ActivationBinding?) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            capture(event)
        }

        override func keyDown(with event: NSEvent) {
            if !capture(event) { NSSound.beep() }
        }

        private func capture(_ event: NSEvent) -> Bool {
            if event.keyCode == kVK_Escape {
                received?(nil)
                return true
            }
            let flags = event.modifierFlags
            guard !flags.isDisjoint(with: [.control, .command, .option]),
                let name = event.charactersIgnoringModifiers, !name.isEmpty
            else { return false }
            var carbon: UInt32 = 0
            var label = ""
            for (modifier, bit, symbol) in [
                (NSEvent.ModifierFlags.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
                (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
            ] where flags.contains(modifier) {
                carbon |= UInt32(bit)
                label += symbol
            }
            var registration: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(event.keyCode), carbon, EventHotKeyID(signature: 0x4656_4B59, id: 1),
                GetApplicationEventTarget(), 0, &registration)
            guard status == noErr, let registration else {
                NSSound.beep()
                return true
            }
            UnregisterEventHotKey(registration)
            label += event.keyCode == kVK_Space ? "Space" : name.uppercased()
            received?(
                .shortcut(
                    code: event.keyCode, modifiers: UInt64(flags.rawValue) & modifierMask,
                    label: label))
            return true
        }
    }
}
