import Foundation
import Testing
import os

@testable import FireVoice

@MainActor
struct SonioxLiveTests {
    private let options = TranscriptionOptions(languages: ["ru", "en"], terms: ["SwiftUI"])

    @Test(.timeLimit(.minutes(1)))
    func sendsConfigurationPCMAndEndMarkerBeforeFinal() async throws {
        let socket = SonioxFixtureSocket()
        let provider = SonioxProvider(socket: { request in
            #expect(request.url?.absoluteString == "wss://stt-rt.soniox.com/transcribe-websocket")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
            return socket
        })
        let session = try await provider.start(key: "fixture-key", options: options)
        defer { session.cancel() }
        let pcm = Data([0, 0x80, 0x34, 0x12])
        try await session.send(pcm)
        var events = session.events.makeAsyncIterator()
        socket.reply(
            #"{"tokens":[{"text":"Use ","is_final":true},{"text":"Sw","is_final":false}]}"#)
        #expect(try await events.next() == .preview("Use Sw"))
        try await session.endAudio()

        let messages = await socket.sent
        try #require(messages.count == 3)
        guard case .string(let config) = messages[0], case .data(let audio) = messages[1],
            case .string(let end) = messages[2]
        else {
            Issue.record("Expected a text configuration, binary audio, and a text end marker")
            return
        }
        let json = try #require(
            JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
        #expect(json["model"] as? String == "stt-rt-v6")
        #expect(json["audio_format"] as? String == "pcm_s16le")
        #expect(json["sample_rate"] as? Int == 16_000)
        #expect(json["num_channels"] as? Int == 1)
        #expect(json["language_hints"] as? [String] == ["ru", "en"])
        #expect(json["context"] as? [String: [String]] == ["terms": ["SwiftUI"]])
        #expect(audio == pcm)
        #expect(end.isEmpty)

        socket.reply(#"{"tokens":[{"text":"SwiftUI","is_final":true}],"finished":true}"#)
        #expect(try await events.next() == .final("Use SwiftUI"))
        #expect(try await events.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingClosesTheConnectionAndFinishesEvents()
        async throws
    {
        let socket = SonioxFixtureSocket()
        let session = try await SonioxProvider(socket: { _ in socket })
            .start(key: "fixture-key", options: options)
        var receiving = socket.receiving.stream.makeAsyncIterator()
        try #require(await receiving.next() == true)
        session.cancel()
        #expect(socket.closed.withLock { $0 } == .normalClosure)
        var events = session.events.makeAsyncIterator()
        #expect(try await events.next() == nil)
    }
}

private actor SonioxFixtureSocket: TranscriptionWebSocket {
    let receiving = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let resumed = OSAllocatedUnfairLock(initialState: false)
    let closed = OSAllocatedUnfairLock<URLSessionWebSocketTask.CloseCode?>(initialState: nil)
    private let replies = AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.makeStream()
    private(set) var sent: [URLSessionWebSocketTask.Message] = []

    nonisolated func resume() { resumed.withLock { $0 = true } }
    nonisolated func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        closed.withLock { $0 = closeCode }
        replies.continuation.finish(throwing: CancellationError())
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard resumed.withLock({ $0 }) else { throw URLError(.notConnectedToInternet) }
        sent.append(message)
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        receiving.continuation.yield(true)
        var iterator = replies.stream.makeAsyncIterator()
        guard let message = try await iterator.next() else { throw CancellationError() }
        return message
    }
    nonisolated func reply(_ json: String) {
        replies.continuation.yield(.string(json))
    }
}
