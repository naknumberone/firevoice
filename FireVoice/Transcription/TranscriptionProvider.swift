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

    init(languages: [String], terms: [String], sessionID: UUID? = nil) {
        self.languages = languages
        self.terms = terms
        self.sessionID = sessionID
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
    var maxRecordingBytes: Int? { get }
    func termIssue(for term: String) -> StaticString?
    func resumePendingCleanup(key: @Sendable () async throws -> String) async
    func transcribe(file: URL, key: String, options: TranscriptionOptions) async throws -> String
    func start(key: String, options: TranscriptionOptions) async throws -> any TranscriptionSession
}

extension TranscriptionProvider {
    var maxRecordingBytes: Int? { nil }
    func termIssue(for term: String) -> StaticString? { nil }
    func resumePendingCleanup(key: @Sendable () async throws -> String) async {}
}

@MainActor
protocol TranscriptionSession: AnyObject {
    var events: AsyncThrowingStream<TranscriptEvent, Error> { get }
    func send(_ pcm: Data) async throws
    func endAudio() async throws
    func cancel()
}

struct DictationError: LocalizedError {
    let errorDescription: String?
    let historyMessage: DiagnosticMessage

    init(_ message: DiagnosticMessage) {
        self.init(message.text, historyMessage: message)
    }

    init(_ message: String, historyMessage: DiagnosticMessage) {
        errorDescription = message
        self.historyMessage = historyMessage
    }
}
