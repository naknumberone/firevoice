import Foundation
import Testing

@testable import FireVoice

struct FireVoiceTests {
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
