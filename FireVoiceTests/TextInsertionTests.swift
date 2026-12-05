import Foundation
import Testing

@testable import FireVoice

@MainActor
struct TextInsertionTests {
    @Test func ambiguousWriteNeverTriggersPaste() throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        field.writeResult = false
        #expect(!insertion.apply("draft", final: false))
        #expect(!insertion.apply("final", final: true))
        #expect(field.pastes == 0)
    }

    @Test func fallbackWaitsForFinalAndRechecksFocus() throws {
        let field = FakeDestination()
        field.supportsWriting = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.apply("draft", final: false))
        field.state = nil
        #expect(!insertion.apply("final", final: true))
        #expect(field.pastes == 0)
    }

    @Test func finalReplacesEarlierDraftOnlyOnce() throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.apply("Fire", final: false))
        #expect(insertion.apply("Fire Voice", final: true))
        #expect(field.state?.value == "Fire Voice")
        #expect(field.pastes == 0)
    }
}

@MainActor
private final class FakeDestination: TextDestination {
    var state: FieldState? = FieldState(value: "", range: NSRange(location: 0, length: 0))
    var supportsWriting = true
    var writeResult = true
    var pastes = 0

    func read() -> FieldState? { state }
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool {
        guard writeResult else { return false }
        state = edit.after
        return true
    }
    func paste(_ edit: FieldEdit, from original: FieldState) -> Bool {
        pastes += 1
        return write(edit, from: original)
    }
}
