import Foundation

struct SonioxProvider: TranscriptionProvider {
    let id = "soniox"
    let name = "Soniox"
    let sampleRate = 16000.0

    var readKey: @Sendable (String) async throws -> String = {
        try await ProviderKey.shared.read(for: $0)
    }
    var http = TranscriptionHTTP.shared

    func apiKey() async throws -> String {
        let key = try await readKey(id)
        try Task.checkCancellation()
        guard !key.isEmpty else { throw DictationError("Add your API key in Dictation settings.") }
        return key
    }

    func start(options: TranscriptionOptions) async throws -> any TranscriptionSession {
        let key = try await apiKey()
        guard let url = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let socket = URLSession.shared.webSocketTask(with: request)
        let config: [String: Any] = [
            "model": "stt-rt-v6", "audio_format": "pcm_s16le", "sample_rate": Int(sampleRate),
            "num_channels": 1, "language_hints": options.languages,
            "context": ["terms": options.terms]
        ]
        let data = try JSONSerialization.data(withJSONObject: config)
        guard let json = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotParseResponse)
        }
        socket.resume()
        do {
            try await withTaskCancellationHandler {
                try await socket.send(.string(json))
                try Task.checkCancellation()
            } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
            }
            return SonioxSession(socket: socket)
        } catch {
            socket.cancel()
            throw error
        }
    }
}

@MainActor
private final class SonioxSession: TranscriptionSession {
    let socket: URLSessionWebSocketTask
    let events: AsyncThrowingStream<TranscriptEvent, Error>
    private let continuation: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    private var reading: Task<Void, Never>?

    init(socket: URLSessionWebSocketTask) {
        self.socket = socket
        (events, continuation) = AsyncThrowingStream.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        reading = Task { await receive() }
    }

    private func receive() async {
        var transcript = SonioxTranscript()
        do {
            while !Task.isCancelled {
                let message = try await socket.receive()
                let data: Data
                switch message {
                case .data(let bytes): data = bytes
                case .string(let json): data = Data(json.utf8)
                @unknown default: throw URLError(.cannotParseResponse)
                }
                if let event = try transcript.consume(data) {
                    continuation.yield(event)
                    if case .final = event {
                        continuation.finish()
                        return
                    }
                }
            }
        } catch { continuation.finish(throwing: error) }
    }

    func send(_ pcm: Data) async throws { try await socket.send(.data(pcm)) }
    func endAudio() async throws { try await socket.send(.string("")) }

    func cancel() {
        reading?.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
        continuation.finish()
    }
}

struct SonioxTranscript {
    private struct Token: Decodable {
        let text: String
        let isFinal: Bool
    }

    private struct Reply: Decodable {
        let tokens: [Token]?
        let finished: Bool?
        let errorCode: Int?
        let errorMessage: String?
    }

    private var confirmed = ""
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    mutating func consume(_ data: Data) throws -> TranscriptEvent? {
        let reply = try decoder.decode(Reply.self, from: data)
        if let code = reply.errorCode {
            throw DictationError(reply.errorMessage ?? "Transcription error (\(code)).")
        }
        var draft = ""
        for token in reply.tokens ?? [] where token.text != "<fin>" && token.text != "<end>" {
            if token.isFinal { confirmed += token.text } else { draft += token.text }
        }
        if reply.finished == true { return .final(confirmed) }
        return reply.tokens == nil ? nil : .preview(confirmed + draft)
    }
}
