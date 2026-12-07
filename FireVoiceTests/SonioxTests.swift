import Foundation
import Testing

@testable import FireVoice

struct SonioxTests {
    @MainActor @Test func recordedFileStopsAtFiveHoursOfMonoPCM() {
        #expect(SonioxProvider().maxRecordingBytes == 576_000_044)
    }

    @Test func revisionsReplaceOnlyTheDraft() throws {
        var transcript = SonioxTranscript()
        let first = Data(
            #"{"tokens":[{"text":"Use ","is_final":true},{"text":"re","is_final":false}]}"#.utf8)
        let second = Data(#"{"tokens":[{"text":"React","is_final":true}]}"#.utf8)
        #expect(try transcript.consume(first) == .preview("Use re"))
        #expect(try transcript.consume(second) == .preview("Use React"))
        #expect(try transcript.consume(Data(#"{"finished":true}"#.utf8)) == .final("Use React"))
    }

    @Test func failureDoesNotBecomeAValidFinal() {
        var transcript = SonioxTranscript()
        #expect(throws: DictationError.self) {
            try transcript.consume(Data(#"{"error_code":401,"error_message":"Invalid key"}"#.utf8))
        }
    }
}
