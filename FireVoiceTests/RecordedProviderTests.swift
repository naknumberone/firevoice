import Foundation
import Testing
import os

@testable import FireVoice

@MainActor
struct RecordedProviderTests {
    private let options = TranscriptionOptions(languages: ["ru", "en"], terms: ["SwiftUI"])

    @Test(arguments: [2_399, 2_400])
    func freshInstallSubmitsOpenAIRecordingsFrom100Milliseconds(sampleCount: Int) async throws {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let field = PasteSpy()
        let panel = SilentPanel()
        let microphone = StubMicrophone(initialPCM: Data(repeating: 1, count: sampleCount * 2)) {}
        let uploads = OSAllocatedUnfairLock(initialState: 0)
        let http = TranscriptionHTTP { request, _ in
            uploads.withLock { $0 += 1 }
            return try response(to: request, json: #"{"text":"готово"}"#)
        }
        let provider = OpenAIProvider(
            socket: { _ in
                Issue.record("A fresh installation started live transcription.")
                return FixtureSocket()
            }, http: http)
        let controller = DictationController(
            settings: settings, providers: [provider],
            panel: panel, microphone: { microphone }, secureInput: { false },
            insertion: { field.insertion })
        defer { controller.shutdown() }
        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        try #require(panel.isVisible)
        #expect(field.phrases.isEmpty)
        controller.handle(.finish)
        try await waitFor { !panel.isVisible }
        let shouldSubmit = sampleCount == 2_400
        #expect(uploads.withLock { $0 } == (shouldSubmit ? 1 : 0))
        #expect(field.phrases == (shouldSubmit ? ["готово"] : []))
        #expect(controller.history.entries.count == (shouldSubmit ? 1 : 0))
        #expect(controller.errors.entries.isEmpty)
    }

    @Test func retryOfShortOpenAIRecordingKeepsAudioAndReportsReasonLocally() async throws {
        let provider = OpenAIProvider(
            http: TranscriptionHTTP { _, _ in
                Issue.record("A recording below the upload minimum reached OpenAI.")
                throw URLError(.badServerResponse)
            })
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let controller = DictationController(
            settings: settings, providers: [provider], panel: SilentPanel(),
            microphone: { StubMicrophone {} })
        defer { controller.shutdown() }
        await controller.prepareTestInput()
        let audio = try WaveRecording(sampleRate: provider.sampleRate)
        try await audio.append(Data(count: 2_048 * MemoryLayout<Int16>.size))
        let contents = try await audio.finish()
        let entry = HistoryEntry(
            id: UUID(), date: .now, duration: contents.duration, providerID: provider.id,
            languages: ["ru"], terms: [], message: "HTTP 400")
        try controller.history.save(entry, audio: audio.url)
        await controller.retryHistory(entry)
        let saved = try #require(controller.history.entries.first)
        #expect(saved.message.contains("too short"))
        #expect(
            FileManager.default.fileExists(atPath: controller.history.audioURL(for: saved).path))
    }

    @Test(arguments: [("wav", "audio/wav"), ("m4a", "audio/mp4")])
    func openAIUploadsOneCompletedRecordingWithBothLanguagesAndDictionary(
        ext: String, mime: String
    ) async throws {
        let contents = Data("recorded audio".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)
        try contents.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let uploads = OSAllocatedUnfairLock(initialState: [URL]())
        let http = TranscriptionHTTP { request, body in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let body = try #require(body)
            uploads.withLock { $0.append(body) }
            let data = try Data(contentsOf: body)
            let form = try #require(String(data: data, encoding: .utf8))
            let header = try #require(request.value(forHTTPHeaderField: "Content-Type"))
            let prefix = "multipart/form-data; boundary="
            try #require(header.hasPrefix(prefix))
            let boundary = header.dropFirst(prefix.count)
            #expect(!boundary.isEmpty)
            #expect(form.hasPrefix("--\(boundary)\r\n"))
            #expect(form.hasSuffix("--\(boundary)--\r\n"))
            for pair in [
                ("model", "gpt-transcribe"), ("languages[]", "ru"), ("languages[]", "en"),
                ("keywords[]", "SwiftUI")
            ] {
                #expect(form.contains("name=\"\(pair.0)\"\r\n\r\n\(pair.1)\r\n"))
            }
            #expect(form.contains("filename=\"dictation.\(ext)\"\r\nContent-Type: \(mime)\r\n"))
            #expect(data.range(of: contents) != nil)
            return try response(to: request, json: #"{"text":"готово"}"#)
        }
        let provider = OpenAIProvider(http: http)
        #expect(
            try await provider.transcribe(file: file, key: "fixture", options: options) == "готово")
        let bodies = uploads.withLock { $0 }
        try #require(bodies.count == 1)
        #expect(!FileManager.default.fileExists(atPath: bodies[0].path))
    }

    @Test(arguments: [false, true])
    func interruptedUploadRemovesTheTemporaryMultipartFile(cancel: Bool) async throws {
        let file = try temporaryAudioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let uploaded = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let http = TranscriptionHTTP { _, body in
            let body = try #require(body)
            try #require(FileManager.default.fileExists(atPath: body.path))
            uploaded.withLock { $0 = body }
            if cancel {
                try await Task.sleep(for: .seconds(30))
                Issue.record("Upload continued after cancellation")
            }
            throw URLError(.networkConnectionLost)
        }
        let provider = OpenAIProvider(http: http)
        let upload = Task {
            try await provider.transcribe(file: file, key: "fixture", options: options)
        }
        defer { upload.cancel() }
        try await waitFor { uploaded.withLock { $0 != nil } }
        if cancel {
            upload.cancel()
            await #expect(throws: CancellationError.self) { try await upload.value }
        } else {
            await #expect(throws: URLError(.networkConnectionLost)) { try await upload.value }
        }
        let body = try #require(uploaded.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: body.path))
    }

    @Test(.timeLimit(.minutes(1)))
    func sonioxFetchesTranscriptOnlyAfterCompletedStatus()
        async throws
    {
        let file = try temporaryAudioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let server = SonioxRecordingServer(statuses: ["queued", "processing", "completed"])
        let provider = SonioxProvider(http: server.http, waitToPoll: { _ in })
        #expect(
            try await provider.transcribe(file: file, key: "fixture", options: options) == "готово")
        try await server.requireCleanup()
        let job = server.jobPath
        #expect(
            await server.requests == [
                "POST /v1/files", "POST /v1/transcriptions",
                "GET " + job, "GET " + job, "GET " + job, "GET " + job + "/transcript",
                "DELETE " + job, "DELETE " + server.filePath
            ])
    }

    @Test(.timeLimit(.minutes(1)))
    func sonioxRejectionDeletesJobAndFileWithoutTranscript()
        async throws
    {
        let file = try temporaryAudioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let server = SonioxRecordingServer(statuses: ["error"])
        let provider = SonioxProvider(http: server.http)
        await #expect(throws: DictationError.self) {
            try await provider.transcribe(file: file, key: "fixture", options: options)
        }
        try await server.requireCleanup()
        #expect(
            await server.requests == [
                "POST /v1/files", "POST /v1/transcriptions", "GET " + server.jobPath,
                "DELETE " + server.jobPath, "DELETE " + server.filePath
            ])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationDuringProcessingDeletesResourcesWithoutTranscript() async throws {
        let file = try temporaryAudioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let server = SonioxRecordingServer(statuses: ["processing"])
        let waiting = AsyncStream<Bool>.makeStream()
        let hold = AsyncStream<Void>.makeStream()
        defer { hold.continuation.finish() }
        let provider = SonioxProvider(
            http: server.http,
            waitToPoll: { _ in
                waiting.continuation.yield(true)
                for await _ in hold.stream {}
                try Task.checkCancellation()
            })
        let task = Task {
            defer { waiting.continuation.finish() }
            return try await provider.transcribe(file: file, key: "fixture", options: options)
        }
        defer { task.cancel() }
        var signal = waiting.stream.makeAsyncIterator()
        try #require(await signal.next() == true)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await server.requireCleanup()
        #expect(
            await server.requests == [
                "POST /v1/files", "POST /v1/transcriptions", "GET " + server.jobPath,
                "DELETE " + server.jobPath, "DELETE " + server.filePath
            ])
    }
}

private actor SonioxRecordingServer {
    private let fileID = UUID().uuidString.lowercased()
    private let jobID = UUID().uuidString.lowercased()
    nonisolated var filePath: String { "/v1/files/" + fileID }
    nonisolated var jobPath: String { "/v1/transcriptions/" + jobID }
    private var statuses: [String]
    private let cleanup = AsyncStream<Bool>.makeStream()
    private(set) var requests: [String] = []

    init(statuses: [String]) { self.statuses = statuses }

    nonisolated var http: TranscriptionHTTP {
        TranscriptionHTTP { request, body in try await self.respond(to: request, body: body) }
    }

    func requireCleanup(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var signal = cleanup.stream.makeAsyncIterator()
        try #require(await signal.next() == true, sourceLocation: sourceLocation)
    }

    private func respond(to request: URLRequest, body: URL?) throws -> (Data, URLResponse) {
        let method = try #require(request.httpMethod)
        let path = try #require(request.url?.path)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        requests.append(method + " " + path)
        switch (method, path) {
        case ("POST", "/v1/files"):
            #expect(body != nil)
            return try response(to: request, json: #"{"id":"\#(fileID)"}"#)
        case ("POST", "/v1/transcriptions"):
            let data = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(json["model"] as? String == "stt-async-v6")
            #expect(json["file_id"] as? String == fileID)
            #expect(json["language_hints"] as? [String] == ["ru", "en"])
            #expect((json["context"] as? [String: [String]])?["terms"] == ["SwiftUI"])
            return try response(to: request, json: #"{"id":"\#(jobID)","status":"queued"}"#)
        case ("GET", jobPath):
            let status = try #require(statuses.first)
            statuses.removeFirst()
            return try response(to: request, json: #"{"status":"\#(status)"}"#)
        case ("GET", jobPath + "/transcript"):
            return try response(to: request, json: #"{"text":"готово"}"#)
        case ("DELETE", jobPath):
            return try response(to: request, json: "", status: 204)
        case ("DELETE", filePath):
            cleanup.continuation.yield(true)
            cleanup.continuation.finish()
            return try response(to: request, json: "", status: 204)
        default:
            Issue.record("Unexpected request: \(method) \(path)")
            throw URLError(.unsupportedURL)
        }
    }
}

private func response(to request: URLRequest, json: String, status: Int = 200) throws -> (
    Data, URLResponse
) {
    let url = try #require(request.url)
    let response = try #require(
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
    return (Data(json.utf8), response)
}

private func temporaryAudioFile() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data([1, 2]).write(to: url)
    return url
}
