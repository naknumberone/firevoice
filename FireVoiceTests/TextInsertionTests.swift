import Foundation
import Testing

@testable import FireVoice

@MainActor
struct TextInsertionTests {
    @Test(arguments: ["", "  \n"])
    func silentDictationPreservesSelectedCode(_ transcript: String) throws {
        let field = FakeDestination()
        let original = FieldState(value: "old()", range: NSRange(location: 0, length: 5))
        field.state = original
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.apply(transcript, final: true))
        #expect(field.state == original)
        #expect(field.writes == 0)
    }

    @Test func changedSelectionSurvivesPendingFinal() throws {
        let field = FakeDestination()
        field.state = FieldState(value: "one two", range: NSRange(location: 0, length: 3))
        let insertion = try #require(TextInsertion(destination: field))
        let changed = FieldState(value: "one two", range: NSRange(location: 4, length: 3))
        field.state = changed
        #expect(!insertion.apply("three", final: true))
        #expect(field.state == changed)
        #expect(field.writes == 0)
    }

    @Test func ambiguousWriteIsNeverRetried() throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        field.writeResult = false
        #expect(!insertion.apply("draft", final: false))
        #expect(!insertion.apply("final", final: true))
        #expect(field.writes == 1)
    }

    @Test func fallbackWaitsForFinalAndRechecksFocus() throws {
        let field = FakeDestination()
        field.supportsWriting = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.apply("draft", final: false))
        field.state = nil
        #expect(!insertion.apply("final", final: true))
        #expect(field.writes == 0)
    }

    @Test func fieldWithoutWritableRangeGetsOnlyFinal() throws {
        let field = FakeDestination()
        field.supportsRange = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.apply("draft", final: false))
        #expect(field.state?.value == "")
        #expect(insertion.apply("final", final: true))
        #expect(field.state?.value == "final")
    }

    @Test func unavailableDirectWriteLeavesBusyEditorAndClipboardUntouched() throws {
        let field = FakeDestination()
        field.supportsWriting = false
        let insertion = try #require(TextInsertion(destination: field))
        #expect(!insertion.apply("final", final: true))
        #expect(field.state?.value == "")
        #expect(field.writes == 0)
    }

    @Test func finalReplacesEarlierDraftOnlyOnce() throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.apply("Fire", final: false))
        #expect(insertion.apply("Fire Voice", final: true))
        #expect(field.state?.value == "Fire Voice")
        #expect(field.writes == 2)
    }

    @Test func unchangedFinalClosesTheInsertion() throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.apply("term", final: false))
        #expect(insertion.apply("term", final: true))
        #expect(!insertion.apply("late correction", final: true))
        #expect(field.state?.value == "term")
        #expect(field.writes == 1)
    }

    @Test func returningToFieldAfterObservedFocusLossDoesNotResumeWrites() throws {
        let field = FakeDestination()
        let insertion = try #require(TextInsertion(destination: field))
        #expect(insertion.apply("draft", final: false))
        let prior = field.state
        field.state = nil
        #expect(!insertion.apply("longer draft", final: false))
        field.state = prior
        #expect(!insertion.apply("final", final: true))
        #expect(field.writes == 1)
    }
}

@MainActor
final class FakeDestination: TextDestination {
    var state: FieldState? = FieldState(value: "", range: NSRange(location: 0, length: 0))
    var supportsWriting = true
    var supportsRange = true
    var writeResult = true
    var writes = 0

    func read() -> FieldState? { state }
    func write(_ edit: FieldEdit, from original: FieldState) -> Bool {
        writes += 1
        guard writeResult else { return false }
        state = edit.after
        return true
    }
}
