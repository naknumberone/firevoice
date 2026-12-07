import Foundation
import Testing

@testable import FireVoice

struct SonioxCleanupTests {
    @MainActor @Test(arguments: [false, true])
    func startupSkipsTheKeyWhenNothingNeedsCleanup(hasActiveUpload: Bool) async throws {
        let fixture = CleanupHTTP(replies: [])
        let cleanup = SonioxCleanup(directory: nil) { message, _ in await fixture.record(message) }
        if hasActiveUpload {
            try await cleanup.begin(operation: UUID(), key: "key", sessionID: nil)
        }
        let provider = SonioxProvider(http: fixture.http, cleanup: cleanup)
        await provider.resumePendingCleanup { try await fixture.credential(available: true) }
        #expect(await fixture.keyReads == 0)
        #expect(await fixture.paths.isEmpty)
    }

    @MainActor @Test func startupResumesPendingCleanupWhenTheKeyBecomesAvailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = CleanupHTTP(replies: [204])
        let cleanup = SonioxCleanup(directory: directory) { message, _ in
            await fixture.record(message)
        }
        let file = UUID()
        let operation = UUID()
        try await cleanup.begin(operation: operation, key: "key", sessionID: nil)
        await cleanup.resolve(.file, id: file, for: operation)
        let restarted = SonioxProvider(
            http: fixture.http,
            cleanup: SonioxCleanup(directory: directory) { message, _ in
                await fixture.record(message)
            })
        await restarted.resumePendingCleanup { try await fixture.credential(available: false) }
        #expect(await fixture.keyReads == 1)
        #expect(await fixture.paths.isEmpty)
        #expect(await fixture.errors == ["Could not access the Soniox key. Cleanup is pending."])
        await restarted.resumePendingCleanup { try await fixture.credential(available: true) }
        #expect(await fixture.keyReads == 2)
        #expect(await fixture.paths == ["/v1/files/" + file.uuidString.lowercased()])
        #expect(await fixture.errors.count == 1)
    }

    @Test func legacyFileAndJobIDsAreCleanedAfterAnUpgrade() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = UUID()
        let job = UUID()
        let receipt = [
            "file": file.uuidString, "job": job.uuidString,
            "credential": "2c70e12b7a0646f92279f427c7b38e7334d8e5389cff167a1dc30e73f826b683"
        ]
        let url = directory.appendingPathComponent(file.uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(receipt).write(to: url)
        let fixture = CleanupHTTP(replies: [204, 204])
        let cleanup = SonioxCleanup(directory: directory) { message, _ in
            await fixture.record(message)
        }
        await cleanup.resume(key: { "key" }, http: fixture.http)
        #expect(
            await fixture.paths == [
                "/v1/transcriptions/" + job.uuidString.lowercased(),
                "/v1/files/" + file.uuidString.lowercased()
            ])
        #expect(await fixture.errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [408, 409, 429, 503, URLError.notConnectedToInternet.rawValue])
    func transientDeletionFailureRetriesTheSameResource(status: Int) async throws {
        let fixture = CleanupHTTP(replies: [status, 204])
        let cleanup = SonioxCleanup(directory: nil, retryDelays: [.zero]) { message, _ in
            await fixture.record(message)
        }
        let operation = UUID()
        let file = UUID()
        try await cleanup.begin(operation: operation, key: "key", sessionID: nil)
        await cleanup.resolve(.file, id: file, for: operation)
        await cleanup.finish(operation: operation, key: "key", http: fixture.http)
        let path = "/v1/files/" + file.uuidString.lowercased()
        #expect(await fixture.paths == [path, path])
        #expect(await fixture.errors.isEmpty)
    }

    @Test func missingJobIsAlreadyDeletedAndAllowsFileCleanup() async throws {
        let fixture = CleanupHTTP(replies: [404, 204])
        let cleanup = SonioxCleanup(directory: nil, retryDelays: [.zero]) { message, _ in
            await fixture.record(message)
        }
        let ids = try await recordJob(in: cleanup)
        await cleanup.finish(operation: ids.operation, key: "key", http: fixture.http)
        #expect(await fixture.paths == [ids.jobPath, ids.filePath])
        #expect(await fixture.errors.isEmpty)
    }

    @Test func anotherProjectsKeyCannotDeletePendingResources() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = CleanupHTTP(replies: [204, 204])
        let cleanup = SonioxCleanup(directory: directory) { message, _ in
            await fixture.record(message)
        }
        let ids = try await recordJob(in: cleanup)
        let restarted = SonioxCleanup(directory: directory) { message, _ in
            await fixture.record(message)
        }
        await restarted.resume(key: { "different project" }, http: fixture.http)
        #expect(await fixture.paths.isEmpty)
        await restarted.resume(key: { "key" }, http: fixture.http)
        #expect(await fixture.paths == [ids.jobPath, ids.filePath])
    }

    @Test(arguments: [409, 401])
    func incompleteJobDeletionKeepsAudioAndRetriesAfterRelaunch(status: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let count = status == 409 ? 2 : 1
        let fixture = CleanupHTTP(replies: Array(repeating: status, count: count))
        let cleanup = SonioxCleanup(directory: directory, retryDelays: [.zero]) { message, _ in
            await fixture.record(message)
        }
        let ids = try await recordJob(in: cleanup)
        await cleanup.finish(operation: ids.operation, key: "key", http: fixture.http)
        #expect(await fixture.paths == Array(repeating: ids.jobPath, count: count))
        let message = try #require(await fixture.errors.first)
        #expect(message.contains(String(status)))
        #expect(!message.contains("private server message"))

        let retry = CleanupHTTP(replies: [404, 204])
        let reopened = SonioxCleanup(directory: directory) { message, _ in
            await retry.record(message)
        }
        await reopened.resume(key: { "key" }, http: retry.http)
        let restarted = SonioxCleanup(directory: directory) { message, _ in
            await retry.record(message)
        }
        await restarted.resume(key: { "key" }, http: retry.http)
        #expect(await retry.paths == [ids.jobPath, ids.filePath])
        #expect(await retry.errors.isEmpty)
    }

    private struct RemoteJob {
        let operation = UUID()
        let file = UUID()
        let job = UUID()
        var jobPath: String { "/v1/transcriptions/" + job.uuidString.lowercased() }
        var filePath: String { "/v1/files/" + file.uuidString.lowercased() }
    }

    private func recordJob(in cleanup: SonioxCleanup) async throws -> RemoteJob {
        let ids = RemoteJob()
        try await cleanup.begin(operation: ids.operation, key: "key", sessionID: nil)
        await cleanup.resolve(.file, id: ids.file, for: ids.operation)
        try await cleanup.prepareJob(for: ids.operation)
        await cleanup.resolve(.job, id: ids.job, for: ids.operation)
        return ids
    }
}

private actor CleanupHTTP {
    var replies: [Int]
    private(set) var paths: [String] = []
    private(set) var errors: [String] = []
    private(set) var keyReads = 0

    init(replies: [Int]) { self.replies = replies }

    nonisolated var http: TranscriptionHTTP {
        TranscriptionHTTP { request, _ in try await self.respond(to: request) }
    }

    func record(_ message: DiagnosticMessage) { errors.append(message.text) }

    func credential(available: Bool) throws -> String {
        keyReads += 1
        guard available else { throw URLError(.userAuthenticationRequired) }
        return "key"
    }

    private func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        #expect(request.httpMethod == "DELETE")
        paths.append(url.path)
        let reply = try #require(replies.first)
        replies.removeFirst()
        if reply < 0 { throw URLError(URLError.Code(rawValue: reply)) }
        let response = try #require(
            HTTPURLResponse(url: url, statusCode: reply, httpVersion: nil, headerFields: nil))
        return (Data(#"{"message":"private server message"}"#.utf8), response)
    }
}
