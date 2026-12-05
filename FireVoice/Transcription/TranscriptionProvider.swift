import Foundation

struct TranscriptionOptions {
    let languages: [String]
    let terms: [String]
}

enum TranscriptEvent: Equatable {
    case preview(String)
    case final(String)
}

@MainActor
protocol TranscriptionProvider {
    var id: String { get }
    var name: String { get }
    var sampleRate: Double { get }
    func transcribe(file: URL, options: TranscriptionOptions) async throws -> String
    func start(options: TranscriptionOptions) async throws -> any TranscriptionSession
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
    init(_ message: String) { errorDescription = message }
}
