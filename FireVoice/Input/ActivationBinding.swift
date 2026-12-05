import Carbon.HIToolbox
import CoreGraphics
import IOKit.hidsystem

enum ActivationBinding: Codable, Equatable, Hashable {
    case leftOption, rightOption
    case leftCommand, rightCommand
    case leftControl, rightControl
    case function
    case shortcut(code: UInt16, modifiers: UInt64, label: String)

    var title: String {
        switch self {
        case .leftOption: "Left Option"
        case .rightOption: "Right Option"
        case .leftCommand: "Left Command"
        case .rightCommand: "Right Command"
        case .leftControl: "Left Control"
        case .rightControl: "Right Control"
        case .function: "Fn / Globe"
        case .shortcut(_, _, let label): label
        }
    }
}

struct ActivationModifier {
    let binding: ActivationBinding
    let code: UInt16
    let flag: CGEventFlags
    private let sideMask: UInt64
    private let oppositeMask: UInt64

    private init(
        _ binding: ActivationBinding, _ code: Int, _ flag: CGEventFlags,
        _ side: Int32 = 0, _ opposite: Int32 = 0
    ) {
        self.binding = binding
        self.code = UInt16(code)
        self.flag = flag
        sideMask = UInt64(side)
        oppositeMask = UInt64(opposite)
    }

    static let all = [
        Self(.leftOption, kVK_Option, .maskAlternate, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK),
        Self(
            .rightOption, kVK_RightOption, .maskAlternate, NX_DEVICERALTKEYMASK,
            NX_DEVICELALTKEYMASK),
        Self(.leftCommand, kVK_Command, .maskCommand, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK),
        Self(
            .rightCommand, kVK_RightCommand, .maskCommand, NX_DEVICERCMDKEYMASK,
            NX_DEVICELCMDKEYMASK),
        Self(.leftControl, kVK_Control, .maskControl, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK),
        Self(
            .rightControl, kVK_RightControl, .maskControl, NX_DEVICERCTLKEYMASK,
            NX_DEVICELCTLKEYMASK),
        Self(.function, kVK_Function, .maskSecondaryFn)
    ]

    static let flags: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn
    ]

    func isPressed(in flags: CGEventFlags, previouslyDown: Bool) -> Bool {
        if flags.rawValue & (sideMask | oppositeMask) != 0 {
            return flags.rawValue & sideMask != 0
        }
        // Some keyboards supply only the shared flag for both sides.
        return flags.contains(flag) && (sideMask == 0 || !previouslyDown)
    }

    func isAlone(in flags: CGEventFlags) -> Bool {
        flags.intersection(Self.flags) == flag && flags.rawValue & oppositeMask == 0
    }
}
