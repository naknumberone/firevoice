import ApplicationServices
import Foundation
import Testing

@testable import FireVoice

struct FireVoiceTests {
    @Test(arguments: [
        (AXError.cannotComplete, nil as AXTextAttribute?),
        (.invalidUIElement, nil), (.apiDisabled, nil), (.attributeUnsupported, .absent),
        (.noValue, .absent)
    ])
    func optionalAccessibilityAttributesDistinguishAbsenceFromAnUnreadableTarget(
        status: AXError, expected: AXTextAttribute?
    ) {
        #expect(AXTextAttribute(status: status, value: nil) == expected)
    }

    @Test func successfulAccessibilityReadRequiresAStringValue() {
        #expect(AXTextAttribute(status: .success, value: kCFBooleanFalse) == nil)
        #expect(AXTextAttribute(status: .success, value: nil) == nil)
        #expect(
            AXTextAttribute(status: .success, value: kAXSecureTextFieldSubrole as CFString)
                == .text(kAXSecureTextFieldSubrole))
    }

    @Test func selectionSurvivesDraftAndEmptyFinal() {
        let field = FieldState(value: "a🪶bc", range: NSRange(location: 1, length: 2))
        var draft = DictatedRange(start: field)
        #expect(draft.edit(field: field, text: "term", final: false) == nil)
        #expect(draft.edit(field: field, text: "", final: true) == nil)
        #expect(draft.edit(field: field, text: "term", final: true)?.range == field.range)
    }

    @Test func externalEditsInvalidateLiveReplacement() {
        let field = FieldState(value: "doc ", range: NSRange(location: 4, length: 0))
        var draft = DictatedRange(start: field)
        let change = draft.edit(field: field, text: "🪶", final: false)
        #expect(change?.after.range.location == 6)
        let modified = FieldState(value: "new ", range: field.range)
        #expect(draft.edit(field: modified, text: "late", final: true) == nil)
    }
}
