import Foundation

enum OpenAIRealtime {
    static let sampleRate = 24_000

    static func configuration(_ options: TranscriptionOptions) throws -> String {
        if let issue = options.terms.lazy.compactMap(termIssue(for:)).first {
            throw DictationError("\(issue)")
        }
        var transcription: [String: Any] = [
            "model": "gpt-live-transcribe", "languages": options.languages
        ]
        if !options.terms.isEmpty { transcription["keywords"] = options.terms }
        let input: [String: Any] = [
            "format": ["type": "audio/pcm", "rate": sampleRate],
            "transcription": transcription, "turn_detection": NSNull()
        ]
        return try message([
            "type": "session.update",
            "session": ["type": "transcription", "audio": ["input": input]]
        ])
    }

    static func message(_ fields: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: fields)
        guard let json = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotDecodeRawData)
        }
        return json
    }
}

struct OpenAIEvent: Decodable {
    let type: String
    let itemId: String?
    let delta: String?
    let transcript: String?
    let error: ServiceError?
    struct ServiceError: Decodable {
        let message: String
    }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let event = try decoder.decode(Self.self, from: data)
        if event.type == "error" {
            throw DictationError(
                event.error?.message ?? "OpenAI rejected the request.",
                historyMessage: "OpenAI rejected the live transcription request.")
        }
        return event
    }
}

struct OpenAITranscript {
    private struct Item {
        var draft = ""
        var result: Result<String, DictationError>?
    }
    private var items: [String: Item] = [:]
    private var previewID: String?
    private var committedID: String?

    mutating func consume(_ event: OpenAIEvent) throws -> TranscriptEvent? {
        guard let id = event.itemId, committedID == nil || committedID == id else { return nil }
        switch event.type {
        case "conversation.item.input_audio_transcription.delta":
            guard let delta = event.delta else { throw URLError(.cannotParseResponse) }
            items[id, default: Item()].draft += delta
            if previewID == nil { previewID = id }
            return previewID == id ? .preview(items[id]?.draft ?? "") : nil
        case "conversation.item.input_audio_transcription.completed":
            guard let text = event.transcript else { throw URLError(.cannotParseResponse) }
            items[id, default: Item()].result = .success(text)
        case "conversation.item.input_audio_transcription.failed":
            let error = DictationError(
                event.error?.message ?? "OpenAI transcription failed.",
                historyMessage: "OpenAI could not transcribe the audio.")
            items[id, default: Item()].result = .failure(error)
        case "input_audio_buffer.committed":
            committedID = id
        default:
            return nil
        }
        return try committedTranscript(for: id)
    }

    private mutating func committedTranscript(for id: String) throws -> TranscriptEvent? {
        guard committedID == id else { return nil }
        if let result = items[id]?.result { return .final(try result.get()) }
        if let prior = previewID, prior != id {
            previewID = id
            return .preview(items[id]?.draft ?? "")
        }
        previewID = id
        return nil
    }
}

extension OpenAIRealtime {
    static func termIssue(for term: String) -> StaticString? {
        guard term.rangeOfCharacter(from: CharacterSet(charactersIn: "<>\r\n")) != nil else {
            return nil
        }
        return "OpenAI dictionary terms cannot contain line breaks or angle brackets."
    }
}
