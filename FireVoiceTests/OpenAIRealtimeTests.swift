import Foundation
import Testing

@testable import FireVoice

struct OpenAIRealtimeTests {
    @Test func sessionConfiguresBilingualPCMAndDictionary() throws {
        let options = TranscriptionOptions(languages: ["ru", "en"], terms: ["useEffect", "C++"])
        let data = Data(try OpenAIRealtime.configuration(options).utf8)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["type"] as? String == "session.update")
        let session = try #require(json["session"] as? [String: Any])
        #expect(session["type"] as? String == "transcription")
        let audio = try #require(session["audio"] as? [String: Any])
        let input = try #require(audio["input"] as? [String: Any])
        #expect(input["turn_detection"] is NSNull)
        let format = try #require(input["format"] as? [String: Any])
        #expect(format["rate"] as? Int == 24000)
        #expect(format["type"] as? String == "audio/pcm")
        let config = try #require(input["transcription"] as? [String: Any])
        #expect(config["model"] as? String == "gpt-live-transcribe")
        #expect(config["languages"] as? [String] == ["ru", "en"])
        #expect(config["keywords"] as? [String] == ["useEffect", "C++"])
    }

    @Test(arguments: ["Array<T>", "a>b", "two\nlines", "two\rlines"])
    func incompatibleKeywordsAreRejectedBeforeRecordingIsSent(_ term: String) {
        #expect(throws: DictationError.self) {
            try OpenAIRealtime.configuration(.init(languages: ["ru", "en"], terms: [term]))
        }
    }

    @Test func deltasArriveDuringSpeechAndOnlyTheCommittedItemCanFinish() throws {
        var transcript = OpenAITranscript()
        #expect(
            try transcript.consume(event("delta", "ours", ["delta": "Подними "]))
                == .preview("Подними "))
        #expect(
            try transcript.consume(event("delta", "ours", ["delta": "post"]))
                == .preview("Подними post"))
        #expect(
            try transcript.consume(event("completed", "other", ["transcript": "unrelated"])) == nil)
        #expect(try transcript.consume(receipt("ours")) == nil)
        #expect(
            try transcript.consume(event("failed", "other", ["error": ["message": "irrelevant"]]))
                == nil)
        #expect(
            try transcript.consume(event("completed", "ours", ["transcript": "Подними PostgreSQL"]))
                == .final("Подними PostgreSQL"))
    }

    @Test func commitAcknowledgementCanFollowCompletion() throws {
        var transcript = OpenAITranscript()
        #expect(try transcript.consume(event("completed", "A", ["transcript": ""])) == nil)
        #expect(try transcript.consume(receipt("A")) == .final(""))
    }

    @Test func commitAcknowledgementCanFollowFailure() throws {
        var failed = OpenAITranscript()
        #expect(
            try failed.consume(event("failed", "B", ["error": ["message": "Model failed"]])) == nil)
        #expect(throws: DictationError.self) { try failed.consume(receipt("B")) }
    }

    private func event(
        _ type: String, _ id: String, _ fields: [String: Any]
    ) throws -> OpenAIEvent {
        var message = fields
        message["type"] = "conversation.item.input_audio_transcription." + type
        message["item_id"] = id
        return try OpenAIEvent.decode(JSONSerialization.data(withJSONObject: message))
    }

    private func receipt(_ id: String) throws -> OpenAIEvent {
        try OpenAIEvent.decode(
            JSONSerialization.data(withJSONObject: [
                "type": "input_audio_buffer.committed", "item_id": id
            ]))
    }
}
