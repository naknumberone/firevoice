import Foundation
import Testing

@testable import FireVoice

@MainActor
struct OpenAIProviderTests {
    private let options = TranscriptionOptions(languages: ["ru", "en"], terms: ["SwiftUI"])

    @Test(.timeLimit(.minutes(1))) func sendsAudioAndFinishesWithServerTranscript() async throws {
        let socket = FixtureSocket()
        let provider = OpenAIProvider(
            socket: { request in
                #expect(
                    request.url?.absoluteString
                        == "wss://api.openai.com/v1/realtime?intent=transcription")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
                return socket
            })
        let session = try await provider.start(key: "fixture-key", options: options)
        defer { session.cancel() }
        var events = session.events.makeAsyncIterator()
        try await session.send(Data([1, 2, 3, 4]))
        let draft = try await events.next()
        #expect(draft == .preview("Swift"))
        try await session.endAudio()
        try await session.endAudio()
        let final = try await events.next()
        #expect(final == .final("SwiftUI"))
        let types = await socket.types
        #expect(
            types == ["session.update", "input_audio_buffer.append", "input_audio_buffer.commit"])
        #expect(await socket.audio == "AQIDBA==")
    }

    @Test(.timeLimit(.minutes(1))) func emptyCaptureFinishesWithoutAnEmptyCommit() async throws {
        let socket = FixtureSocket()
        let provider = OpenAIProvider(socket: { _ in socket })
        let session = try await provider.start(key: "fixture-key", options: options)
        defer { session.cancel() }
        try await session.endAudio()
        var events = session.events.makeAsyncIterator()
        let final = try await events.next()
        #expect(final == .final(""))
        #expect(await socket.types == ["session.update"])
    }

    @Test(.timeLimit(.minutes(1))) func serverRejectionFailsBeforeCapturingSession() async {
        let socket = FixtureSocket(
            acknowledgement: #"{"type":"error","error":{"message":"Access denied"}}"#)
        let provider = OpenAIProvider(socket: { _ in socket })
        do {
            _ = try await provider.start(key: "fixture-key", options: options)
            Issue.record("Rejected configuration opened a session")
        } catch { #expect(error.localizedDescription == "Access denied") }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingHandshakeClosesSocket() async {
        let socket = FixtureSocket(acknowledgement: nil)
        let provider = OpenAIProvider(socket: { _ in socket })
        let opening = Task { _ = try await provider.start(key: "fixture-key", options: options) }
        for await _ in socket.configured.stream { break }
        opening.cancel()
        await #expect(throws: (any Error).self) { try await opening.value }
        var closed = socket.closed.stream.makeAsyncIterator()
        #expect(await closed.next() == .goingAway)
    }
}

actor FixtureSocket: TranscriptionWebSocket {
    private let replies = AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.makeStream()
    private let acknowledgement: String?
    let configured = AsyncStream<Void>.makeStream()
    let closed = AsyncStream<URLSessionWebSocketTask.CloseCode>.makeStream()
    private(set) var types: [String] = []
    private(set) var audio: String?

    init(acknowledgement: String? = #"{"type":"session.updated"}"#) {
        self.acknowledgement = acknowledgement
    }

    nonisolated func resume() {}
    nonisolated func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        closed.continuation.yield(closeCode)
        replies.continuation.finish(throwing: CancellationError())
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard case .string(let value) = message,
            let json = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
            let type = json["type"] as? String
        else { throw URLError(.badServerResponse) }
        types.append(type)
        switch type {
        case "session.update":
            reply(#"{"type":"session.created"}"#)
            configured.continuation.yield(())
            if let acknowledgement { reply(acknowledgement) }
        case "input_audio_buffer.append":
            audio = json["audio"] as? String
            reply(
                #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"i","delta":"Swift"}"#
            )
        case "input_audio_buffer.commit":
            reply(#"{"type":"input_audio_buffer.committed","item_id":"i"}"#)
            reply(
                #"{"type":"conversation.item.input_audio_transcription.completed","#
                    + #""item_id":"i","transcript":"SwiftUI"}"#
            )
        default: throw URLError(.badServerResponse)
        }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator = replies.stream.makeAsyncIterator()
        guard let message = try await iterator.next() else {
            throw URLError(.networkConnectionLost)
        }
        return message
    }

    private func reply(_ json: String) {
        replies.continuation.yield(.string(json))
    }
}
