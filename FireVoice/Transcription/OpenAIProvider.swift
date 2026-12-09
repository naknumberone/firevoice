import Foundation

extension TranscriptionWebSocket {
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
    let name: StaticString = "OpenAI"
    let sampleRate = Double(OpenAIRealtime.sampleRate)
    let minimumFileDuration: TimeInterval = 0.1
    let maxRecordingBytes: Int? = 25_000_000
    var uploadSegments: SegmentPolicy? = .standard

    func termIssue(for term: String) -> StaticString? { OpenAIRealtime.termIssue(for: term) }

    var socket: (URLRequest) -> any TranscriptionWebSocket = {
        URLSession.shared.webSocketTask(with: $0)
    }

    var http = TranscriptionHTTP.shared

    /// Any reply leaves an open connection to the upload host. The request carries no key.
    func prepareUpload() async {
        guard let url = URL(string: "https://api.openai.com/v1/models") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        _ = try? await http.perform(request, nil)
    }

    func transcribe(file: URL, key: String, options: TranscriptionOptions) async throws -> String {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let size, let maxRecordingBytes, size > maxRecordingBytes {
            throw DictationError("The recording exceeds OpenAI’s 25 MB file limit.")
        }
        let request = try TranscriptionHTTP.request(
            "https://api.openai.com/v1/audio/transcriptions", key: key, method: "POST")
        let fields =
            [("model", "gpt-transcribe")] + options.languages.map { ("languages[]", $0) }
            + options.terms.map { ("keywords[]", $0) }
            + (options.context.map { [("prompt", $0)] } ?? [])
        let data = try await http.upload(file, fields: fields, request: request)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let reply = try decoder.decode(OpenAIRecordedReply.self, from: data)
        if let usage = reply.usage { DictationTrace.upload?.record(usage.event) }
        return reply.text
    }

    func start(
        key: String, options: TranscriptionOptions
    ) async throws -> any TranscriptionSession {
        let config = try OpenAIRealtime.configuration(options)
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

private struct OpenAIRecordedReply: Decodable {
    let text: String
    let usage: Usage?

    /// What the request was billed, by audio duration or by tokens.
    struct Usage: Decodable {
        let seconds: Double?
        let inputTokens: Int?
        let outputTokens: Int?

        var event: DiagnosticMessage {
            if let seconds { return "upload.usage billedMs=\(Int((seconds * 1000).rounded()))" }
            let input = inputTokens ?? 0
            let output = outputTokens ?? 0
            return "upload.usage inputTokens=\(input) outputTokens=\(output)"
        }
    }
}

@MainActor
private final class OpenAISession: TranscriptionSession {
    private let connection: any TranscriptionWebSocket
    let events: AsyncThrowingStream<TranscriptEvent, Error>
    private let output: AsyncThrowingStream<TranscriptEvent, Error>.Continuation
    private var reading: Task<Void, Never>?
    private var hasAudio = false
    private var ended = false

    init(_ connection: any TranscriptionWebSocket) {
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
