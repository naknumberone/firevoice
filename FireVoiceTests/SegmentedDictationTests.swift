import Foundation
import Testing
import os

@testable import FireVoice

/// A long recorded dictation is transcribed in parts while the user is still speaking.
@MainActor
struct SegmentedDictationTests {
    private let policy = SegmentPolicy(
        minimum: 1, pause: 0.5, relaxedAfter: 3, relaxedPause: 0.25, confirmation: 0.5)

    @Test(.timeLimit(.minutes(1)))
    func longRecordingIsTranscribedInPartsWhileItContinues() async throws {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        let requested = AsyncStream<Void>.makeStream()
        var contexts: [String?] = []
        var replies = ["Первая часть.", "Вторая часть."]
        var final: String?
        let log = DiagnosticCapture()
        let run = TranscriptionRun(trace: log.trace) {
            if case .final(let text) = $0 { final = text }
            if case .failure(let error) = $0 { Issue.record(error) }
        }
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 16_000, segments: policy) { _, context in
                contexts.append(context)
                requested.continuation.yield()
                return replies.removeFirst()
            }
        ) { throw DictationError("Unexpected live connection") }
        for piece in [tone(1.5), silence(0.8), tone(1.5)] { audio.continuation.yield(piece) }
        // The first part is requested while the recording continues, however busy the Mac is.
        for await _ in requested.stream { break }
        #expect(contexts.count == 1)
        #expect(final == nil)
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(final == "Первая часть. Вторая часть.")
        #expect(contexts == [nil, "Первая часть."])
        #expect(log.entries.contains { $0.text.hasPrefix("upload.split frames=") })
    }

    @Test func shortRecordingIsStillOneRequestWithItsTextUntouched() async throws {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        var contexts: [String?] = []
        var final: String?
        let run = TranscriptionRun { if case .final(let text) = $0 { final = text } }
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 16_000, segments: policy) { _, context in
                contexts.append(context)
                return " Короткая фраза. "
            }
        ) { throw DictationError("Unexpected live connection") }
        audio.continuation.yield(tone(0.5))
        run.expectFinal()
        audio.continuation.finish()
        await run.wait()
        #expect(final == " Короткая фраза. ")
        #expect(contexts == [nil])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func leavingTheFileRouteStopsThePartsInFlight(promoted: Bool) async throws {
        let audio = AsyncThrowingStream<Data, Error>.makeStream()
        let session = MemorySession()
        let reply = AsyncStream<Void>.makeStream()
        let progress = AsyncStream<Void>.makeStream()
        var requests = 0
        var interrupted = false
        var updates: [String] = []
        let run = TranscriptionRun { if case .final(let text) = $0 { updates.append(text) } }
        run.start(
            audio: audio.stream,
            input: .recorded(sampleRate: 16_000, segments: policy) { _, _ in
                requests += 1
                progress.continuation.yield()
                for await _ in reply.stream {}
                interrupted = Task.isCancelled
                progress.continuation.yield()
                throw CancellationError()
            }
        ) { session }
        let spoken = [tone(1.5), silence(0.8), tone(1.5)]
        for piece in spoken { audio.continuation.yield(piece) }
        var steps = progress.stream.makeAsyncIterator()
        await steps.next()
        #expect(requests == 1)
        if promoted {
            run.enableLive()
            audio.continuation.yield(tone(0.1))
            await steps.next()
            #expect(interrupted)
            run.expectFinal()
            audio.continuation.finish()
            await run.wait()
            #expect(updates == ["finished"])
            #expect(session.sent.reduce(Data(), +) == spoken.reduce(Data(), +) + tone(0.1))
        } else {
            run.cancel()
            await steps.next()
            #expect(interrupted)
            audio.continuation.finish()
            await run.wait()
            #expect(updates.isEmpty)
        }
        #expect(requests == 1)
    }

    @Test(arguments: [nil, "конец первой части."])
    func openAISendsTheEndOfThePreviousPartAsThePrompt(context: String?) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let forms = OSAllocatedUnfairLock(initialState: [Data]())
        let provider = OpenAIProvider(
            http: TranscriptionHTTP { request, body in
                let form = try Data(contentsOf: try #require(body))
                forms.withLock { $0.append(form) }
                return try reply(to: request, text: "готово")
            })
        let options = TranscriptionOptions(languages: ["ru", "en"], terms: [])
            .continuing(context)
        _ = try await provider.transcribe(file: file, key: "fixture", options: options)
        let form = try #require(forms.withLock { $0.first })
        if let context {
            #expect(form.holds("name=\"prompt\"\r\n\r\n\(context)\r\n"))
        } else {
            #expect(!form.holds("name=\"prompt\""))
        }
    }

    @Test(arguments: [
        (#"{"type":"duration","seconds":12.5}"#, "upload.usage billedMs=12500"),
        (
            #"{"type":"tokens","input_tokens":14,"output_tokens":45,"total_tokens":59}"#,
            "upload.usage inputTokens=14 outputTokens=45"
        )
    ])
    func openAIRequestTracesWhatItWasBilled(usage: String, event: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = OpenAIProvider(
            http: TranscriptionHTTP { request, _ in
                let url = try #require(request.url)
                let response = try #require(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (Data(#"{"text":"готово","usage":\#(usage)}"#.utf8), response)
            })
        let log = DiagnosticCapture()
        let options = TranscriptionOptions(languages: ["ru", "en"], terms: [])
        let text = try await log.trace.timingUpload(of: file) {
            try await provider.transcribe(file: file, key: "fixture", options: options)
        }
        #expect(text == "готово")
        #expect(log.entries.map(\.text).contains(event))
    }

    @Test(.timeLimit(.minutes(1)))
    func openAIDictationUploadsPartsAndPastesTheJoinedText() async throws {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let pasted = AsyncStream<String>.makeStream()
        let requested = AsyncStream<Void>.makeStream()
        let microphone = StubMicrophone(initialPCM: nil) {}
        let posts = OSAllocatedUnfairLock(initialState: [Data]())
        let http = TranscriptionHTTP { request, body in
            // The warm-up request needs no reply.
            guard request.httpMethod == "POST" else { throw URLError(.cancelled) }
            let form = try Data(contentsOf: try #require(body))
            let count = posts.withLock {
                $0.append(form)
                return $0.count
            }
            requested.continuation.yield()
            return try reply(to: request, text: count == 1 ? "Первая часть." : "Вторая часть.")
        }
        let provider = OpenAIProvider(
            uploadSegments: policy,
            socket: { _ in
                Issue.record("A recorded dictation opened a live session.")
                return FixtureSocket()
            }, http: http)
        let controller = DictationController(
            settings: settings, providers: [provider], panel: SilentPanel(),
            microphone: { microphone }, secureInput: { false },
            insertion: { reporting(to: pasted.continuation) })
        defer { controller.shutdown() }
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        let spoken = [
            tone(1.5, rate: 24_000), silence(0.8, rate: 24_000), tone(1.5, rate: 24_000)
        ]
        for piece in spoken { microphone.output.continuation.yield(piece) }
        // The first part is requested while the key is still held.
        for await _ in requested.stream { break }
        #expect(posts.withLock { $0.count } == 1)
        controller.handle(.finish)
        var texts = pasted.stream.makeAsyncIterator()
        #expect(await texts.next() == "Первая часть. Вторая часть.")
        let forms = posts.withLock { $0 }
        try #require(forms.count == 2)
        #expect(!forms[0].holds("name=\"prompt\""))
        #expect(forms[1].holds("name=\"prompt\"\r\n\r\nПервая часть.\r\n"))
        try await waitFor {
            controller.history.entries.first?.transcript == "Первая часть. Вторая часть."
        }
    }

    private func reporting(to pasted: AsyncStream<String>.Continuation) -> TextInsertion {
        TextInsertion { text in
            pasted.yield(text)
            return true
        }
    }

    /// Loud enough to count as speech whether or not the voice activity model has loaded.
    private func tone(_ seconds: Double, rate: Int = 16_000) -> Data {
        (0..<Int(seconds * Double(rate))).map {
            Int16(12_000 * sin(2 * Double.pi * 440 * Double($0) / Double(rate)))
        }.withUnsafeBytes { Data($0) }
    }

    private func silence(_ seconds: Double, rate: Int = 16_000) -> Data {
        Data(count: Int(seconds * Double(rate)) * 2)
    }
}

extension Data {
    /// A multipart body carries audio bytes, so its fields are found without decoding it.
    fileprivate func holds(_ text: String) -> Bool { range(of: Data(text.utf8)) != nil }
}

private func reply(to request: URLRequest, text: String) throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    let response = try #require(
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
    return (try JSONSerialization.data(withJSONObject: ["text": text]), response)
}
