import Foundation
import Testing

@testable import FireVoice

@MainActor
struct SonioxReconciliationTests {
    @Test func missingAudioFailsLocallyWithoutARecoveryRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let http = TranscriptionHTTP { _, _ in
            Issue.record("Contacted Soniox after local multipart preparation failed")
            throw URLError(.cannotConnectToHost)
        }
        let cleanup = SonioxCleanup(directory: directory, retryDelays: []) { _, _ in
            Issue.record("Reported a remote cleanup failure for a local file error")
        }
        let provider = SonioxProvider(http: http, cleanup: cleanup)
        do {
            _ = try await provider.transcribe(
                file: directory.appendingPathComponent("missing.wav"), key: "key",
                options: .init(languages: [], terms: []))
            Issue.record("Accepted a missing input file")
        } catch let error as CocoaError {
            #expect(error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        await provider.resumePendingCleanup {
            Issue.record("Accessed a credential for an upload that never started")
            return ""
        }
    }

    @Test func unreadableJournalPreventsUpload() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let http = TranscriptionHTTP { _, _ in
            Issue.record("Uploaded private audio without a cleanup record")
            throw URLError(.cannotConnectToHost)
        }
        let provider = SonioxProvider(
            http: http, cleanup: SonioxCleanup(directory: file) { _, _ in })
        await #expect(throws: DictationError.self) {
            try await provider.transcribe(
                file: file, key: "key", options: .init(languages: [], terms: []))
        }
    }

    @Test(arguments: [false, true])
    func lostPostIsRecoveredByReferenceAfterLateVisibility(lostJob: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("audio.wav")
        try Data([1, 2]).write(to: file)
        let session = UUID()
        let journal = directory.appendingPathComponent("journal")
        let snapshot = directory.appendingPathComponent("journal-at-request")
        let fixture = LostSonioxResponse(
            lostJob: lostJob, journal: journal, snapshot: snapshot, session: session)
        let cleanup = SonioxCleanup(directory: journal, retryDelays: []) { _, session in
            await fixture.report(session)
        }
        let provider = SonioxProvider(http: fixture.http, cleanup: cleanup)
        await #expect(throws: URLError.self) {
            try await provider.transcribe(
                file: file, key: "key", options: .init(languages: [], terms: [], sessionID: session)
            )
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while await fixture.reported.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        #expect(await fixture.reported == [session])
        #expect(await fixture.deleted.isEmpty)

        await fixture.makeVisible()
        let reopened = SonioxProvider(
            http: fixture.http,
            cleanup: SonioxCleanup(directory: snapshot, retryDelays: []) { _, _ in
                Issue.record("Could not reconcile a visible resource")
            })
        await reopened.resumePendingCleanup { "wrong project" }
        #expect(await fixture.deleted.isEmpty)
        await reopened.resumePendingCleanup { "key" }
        let expected =
            (lostJob ? ["/v1/transcriptions/" + fixture.job] : []) + ["/v1/files/" + fixture.file]
        #expect(await fixture.deleted == expected)
        await reopened.resumePendingCleanup {
            Issue.record("Retained a completed cleanup record")
            return ""
        }
    }
}

private actor LostSonioxResponse {
    nonisolated let file = UUID().uuidString.lowercased()
    nonisolated let job = UUID().uuidString.lowercased()
    let lostJob: Bool
    let journal: URL
    let snapshot: URL
    let session: UUID
    private var reference: String?
    private var visible = false
    private(set) var deleted: [String] = []
    private(set) var reported: [UUID?] = []

    init(lostJob: Bool, journal: URL, snapshot: URL, session: UUID) {
        self.lostJob = lostJob
        self.snapshot = snapshot
        self.journal = journal
        self.session = session
    }
    nonisolated var http: TranscriptionHTTP {
        TranscriptionHTTP { request, body in try await self.respond(request, body: body) }
    }
    func makeVisible() { visible = true }
    func report(_ session: UUID?) { reported.append(session) }

    private func loseResponse() throws -> Never {
        // Relaunch sees only the state saved before the service accepted the POST.
        try FileManager.default.copyItem(at: journal, to: snapshot)
        throw URLError(.networkConnectionLost)
    }

    private func listing(_ url: URL) throws -> [String: Any] {
        let kind = url.lastPathComponent
        #expect(kind == (lostJob ? "transcriptions" : "files"))
        let opaque = "next+/=&"
        let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(
            where: { $0.name == "cursor" })?.value
        if let cursor {
            #expect(cursor == opaque)
            let mine = ["id": lostJob ? job : file, "client_reference_id": try #require(reference)]
            return [kind: visible ? [mine] : []]
        }
        let other = ["id": UUID().uuidString, "client_reference_id": "unrelated"]
        return [kind: [other], "next_page_cursor": opaque]
    }

    private func respond(_ request: URLRequest, body: URL?) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key")
        let json: [String: Any]
        switch (request.httpMethod, url.path) {
        case ("POST", "/v1/files"):
            let contents = try String(contentsOf: #require(body), encoding: .utf8)
            let marker = "name=\"client_reference_id\"\r\n\r\n"
            let start = try #require(contents.range(of: marker)?.upperBound)
            reference = String(contents[start...].prefix(while: { !$0.isNewline }))
            let operation = try #require(reference.flatMap(UUID.init(uuidString:)))
            #expect(operation != session)
            let receipt = try #require(
                FileManager.default.contentsOfDirectory(
                    at: journal, includingPropertiesForKeys: nil
                ).first)
            #expect(
                try String(contentsOf: receipt, encoding: .utf8).lowercased().contains(
                    operation.uuidString.lowercased()))
            if !lostJob { try loseResponse() }
            json = ["id": file]
        case ("POST", "/v1/transcriptions"):
            let data = try #require(request.httpBody)
            let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(payload["client_reference_id"] as? String == reference)
            try loseResponse()
        case ("GET", "/v1/files"), ("GET", "/v1/transcriptions"):
            json = try listing(url)
        case ("DELETE", _):
            deleted.append(url.path)
            json = [:]
        default: throw URLError(.unsupportedURL)
        }
        let response = try #require(
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (try JSONSerialization.data(withJSONObject: json), response)
    }
}
