import Foundation

protocol TranscriptionWebSocket: Sendable {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: TranscriptionWebSocket {}

struct TranscriptionOptions {
    let languages: [String]
    let terms: [String]
    let sessionID: UUID?
    /// The end of the text already transcribed from an earlier part of the same recording.
    private(set) var context: String?

    init(languages: [String], terms: [String], sessionID: UUID? = nil) {
        self.languages = languages
        self.terms = terms
        self.sessionID = sessionID
    }

    func continuing(_ context: String?) -> Self {
        var options = self
        options.context = context
        return options
    }
}

enum TranscriptEvent: Equatable {
    case preview(String)
    case final(String)
}

@MainActor
protocol TranscriptionProvider {
    var id: String { get }
    var name: StaticString { get }
    var sampleRate: Double { get }
    var minimumFileDuration: TimeInterval { get }
    var maxRecordingBytes: Int? { get }
    /// Set by a provider whose recorded uploads may be split at pauses and sent in parts.
    var uploadSegments: SegmentPolicy? { get }
    func termIssue(for term: String) -> StaticString?
    func resumePendingCleanup(key: @Sendable () async throws -> String) async
    /// Opens the connection a recorded upload will use, so the upload does not wait for it.
    func prepareUpload() async
    func transcribe(file: URL, key: String, options: TranscriptionOptions) async throws -> String
    func start(key: String, options: TranscriptionOptions) async throws -> any TranscriptionSession
}

extension TranscriptionProvider {
    var minimumFileDuration: TimeInterval { 0 }
    var maxRecordingBytes: Int? { nil }
    var uploadSegments: SegmentPolicy? { nil }
    func termIssue(for term: String) -> StaticString? { nil }
    func resumePendingCleanup(key: @Sendable () async throws -> String) async {}
    func prepareUpload() async {}
}

@MainActor
protocol TranscriptionSession: AnyObject {
    var events: AsyncThrowingStream<TranscriptEvent, Error> { get }
    func send(_ pcm: Data) async throws
    func endAudio() async throws
    func cancel()
}

enum DictationError: LocalizedError {
    case noSpeech
    case message(String, historyMessage: DiagnosticMessage)

    var errorDescription: String? {
        switch self {
        case .noSpeech: historyMessage.text
        case .message(let description, _): description
        }
    }

    var historyMessage: DiagnosticMessage {
        switch self {
        case .noSpeech: "No speech was recognized."
        case .message(_, let diagnostic): diagnostic
        }
    }

    init(_ message: DiagnosticMessage) {
        self.init(message.text, historyMessage: message)
    }

    init(_ message: String, historyMessage: DiagnosticMessage) {
        self = .message(message, historyMessage: historyMessage)
    }
}
