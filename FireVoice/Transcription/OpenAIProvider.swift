import Foundation

protocol OpenAIWebSocket: Sendable {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: OpenAIWebSocket {}

extension OpenAIWebSocket {
    fileprivate func nextEvent() async throws -> OpenAIEvent {
        switch try await receive() {
        case .data(let data): return try OpenAIEvent.decode(data)
        case .string(let json): return try OpenAIEvent.decode(Data(json.utf8))
        @unknown default: throw URLError(.cannotParseResponse)
        }
    }
}

struct OpenAIProvider: TranscriptionProvider {
    let id = "openai"
    let name = "OpenAI"
    let sampleRate = Double(OpenAIRealtime.sampleRate)
    var readKey: @Sendable (String) async throws -> String = {
        try await ProviderKey.shared.read(for: $0)
    }
    var socket: (URLRequest) -> any OpenAIWebSocket = { URLSession.shared.webSocketTask(with: $0) }

    var http = TranscriptionHTTP.shared

    private func apiKey() async throws -> String {
        let key = try await readKey(id)
        try Task.checkCancellation()
        guard !key.isEmpty else {
            throw DictationError("Add your OpenAI API key in Dictation settings.")
        }
        return key
    }

    func transcribe(file: URL, options: TranscriptionOptions) async throws -> String {
        try options.validateOpenAIKeywords()
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let size, size > 25_000_000 {
            throw DictationError("The recording exceeds OpenAI’s 25 MB file limit.")
        }
        let key = try await apiKey()
        let request = try TranscriptionHTTP.request(
            "https://api.openai.com/v1/audio/transcriptions", key: key, method: "POST")
        let fields =
            [("model", "gpt-transcribe")] + options.languages.map { ("languages[]", $0) }
            + options.terms.map { ("keywords[]", $0) }
        let data = try await http.upload(file, fields: fields, request: request)
        return try JSONDecoder().decode(RecordedTranscript.self, from: data).text
    }

    func start(options: TranscriptionOptions) async throws -> any TranscriptionSession {
        let config = try OpenAIRealtime.configuration(options)
        let key = try await apiKey()
        guard let url = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let connection = socket(request)
        connection.resume()
        do {
            return try await withTaskCancellationHandler {
                try await connection.send(.string(config))
                while true {
                    let event = try await connection.nextEvent()
                    try Task.checkCancellation()
                    if event.type == "session.updated" { return OpenAISession(connection) }
                }
            } onCancel: {
                connection.cancel(with: .goingAway, reason: nil)
            }
        } catch {
            connection.cancel(with: .goingAway, reason: nil)
            throw error
        }
    }
}

@MainActor
private final class OpenAISession: TranscriptionSession {
    private let connection: any OpenAIWebSocket
    let events: AsyncThrowingStream<TranscriptEvent, Error>
    private let output: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    private var reading: Task<Void, Never>?
    private var hasAudio = false
    private var ended = false

    init(_ connection: any OpenAIWebSocket) {
        self.connection = connection
        (events, output) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        reading = Task { await receive() }
    }

    private func receive() async {
        var transcript = OpenAITranscript()
        do {
            while !Task.isCancelled {
                let event = try await connection.nextEvent()
                if let update = try transcript.consume(event) {
                    output.yield(update)
                    if case .final = update {
                        output.finish()
                        return
                    }
                }
            }
        } catch { output.finish(throwing: error) }
    }

    func send(_ pcm: Data) async throws {
        guard !ended else { throw CancellationError() }
        guard !pcm.isEmpty else { return }
        let message = try OpenAIRealtime.message([
            "type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()
        ])
        try await connection.send(.string(message))
        hasAudio = true
    }

    func endAudio() async throws {
        guard !ended else { return }
        ended = true
        if hasAudio {
            try await connection.send(.string(#"{"type":"input_audio_buffer.commit"}"#))
        } else {
            output.yield(.final(""))
            output.finish()
        }
    }

    func cancel() {
        ended = true
        reading?.cancel()
        connection.cancel(with: .normalClosure, reason: nil)
        output.finish()
    }
}
