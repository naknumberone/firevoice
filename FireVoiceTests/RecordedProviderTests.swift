import Foundation
import Testing

@testable import FireVoice

@MainActor
struct RecordedProviderTests {
    private let options = TranscriptionOptions(languages: ["ru", "en"], terms: ["SwiftUI"])

    @Test func freshInstallInsertsOpenAITranscriptAfterKeyRelease() async throws {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        let field = FakeDestination()
        let microphone = StubMicrophone {}
        let http = TranscriptionHTTP { request, body in
            #expect(request.url?.path == "/v1/audio/transcriptions")
            #expect(body != nil)
            return try response(to: request, json: #"{"text":"готово"}"#)
        }
        let provider = OpenAIProvider(
            readKey: { _ in "fixture" },
            socket: { _ in
                Issue.record("A fresh installation started live transcription.")
                return FixtureSocket()
            }, http: http)
        let controller = DictationController(
            settings: settings, providers: [provider],
            panel: SilentPanel(), microphone: { microphone }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })
        defer { controller.shutdown() }
        controller.handle(.arm)
        controller.handle(.hold)
        microphone.output.continuation.yield(Data([1, 2, 3, 4]))
        #expect(field.writes == 0)
        controller.handle(.finish)
        await wait { field.state?.value == "готово" }
        #expect(field.writes == 1)
    }

    @Test func openAIUploadsOneCompletedRecordingWithBothLanguagesAndDictionary() async throws {
        let contents = Data("recorded audio".utf8)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try contents.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let http = TranscriptionHTTP { request, body in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/transcriptions")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            let data = try Data(contentsOf: #require(body))
            let form = try #require(String(data: data, encoding: .utf8))
            for pair in [
                ("model", "gpt-transcribe"), ("languages[]", "ru"), ("languages[]", "en"),
                ("keywords[]", "SwiftUI")
            ] {
                #expect(form.contains("name=\"\(pair.0)\"\r\n\r\n\(pair.1)\r\n"))
            }
            #expect(data.range(of: contents) != nil)
            return try response(to: request, json: #"{"text":"готово"}"#)
        }
        let provider = OpenAIProvider(readKey: { _ in "fixture" }, http: http)
        #expect(try await provider.transcribe(file: file, options: options) == "готово")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func sonioxUploadsPollsAndRemovesItsResources(rejected: Bool) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let fileID = UUID().uuidString.lowercased()
        let jobID = UUID().uuidString.lowercased()
        let deleted = AsyncStream<String>.makeStream()
        let http = TranscriptionHTTP { request, body in
            let path = try #require(request.url?.path)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            switch (request.httpMethod, path) {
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
            case ("GET", "/v1/transcriptions/" + jobID):
                return try response(
                    to: request,
                    json: rejected
                        ? #"{"status":"error","error_message":"bad audio"}"#
                        : #"{"status":"completed"}"#)
            case ("GET", "/v1/transcriptions/" + jobID + "/transcript"):
                #expect(!rejected)
                return try response(to: request, json: #"{"text":"готово"}"#)
            case ("DELETE", _):
                deleted.continuation.yield(path)
                if path == "/v1/files/" + fileID { deleted.continuation.finish() }
                return try response(to: request, json: "", status: 204)
            default:
                throw URLError(.unsupportedURL)
            }
        }
        let provider = SonioxProvider(readKey: { _ in "fixture" }, http: http)
        if rejected {
            await #expect(throws: DictationError.self) {
                try await provider.transcribe(file: file, options: options)
            }
        } else {
            #expect(try await provider.transcribe(file: file, options: options) == "готово")
        }
        var paths: [String] = []
        for await path in deleted.stream { paths.append(path) }
        #expect(paths == ["/v1/transcriptions/" + jobID, "/v1/files/" + fileID])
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
