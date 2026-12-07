import CryptoKit
import Foundation

actor SonioxCleanup {
    static let defaultDirectory = URL.applicationSupportDirectory.appending(
        path: "FireVoice/SonioxCleanup")

    private struct Entry: Codable {
        let reference: UUID
        let credential: String
        let sessionID: UUID?
        let started: Date
        var awaiting: SonioxResource?
        var files: [UUID] = []
        var jobs: [UUID] = []

        mutating func resolve(_ kind: SonioxResource, ids: [UUID]) {
            if kind == .file { files = ids } else { jobs = ids }
            awaiting = nil
        }
    }

    private struct LegacyEntry: Decodable {
        let file: UUID
        let job: UUID?
        let credential: String
    }

    private let directory: URL?
    private let retryDelays: [Duration]
    private let report: @Sendable (DiagnosticMessage, UUID?) async -> Void
    private var entries: [UUID: Entry] = [:]
    private var transcribing: Set<UUID> = []
    private var deleting: Set<UUID> = []

    init(
        directory: URL?,
        retryDelays: [Duration] = [
            .seconds(1), .seconds(5), .seconds(15), .seconds(45), .seconds(90), .seconds(150)
        ],
        report: @escaping @Sendable (DiagnosticMessage, UUID?) async -> Void
    ) {
        self.directory = directory
        self.retryDelays = retryDelays
        self.report = report
    }

    func begin(operation reference: UUID, key: String, sessionID: UUID?) throws {
        try Task.checkCancellation()
        let entry = Entry(
            reference: reference, credential: fingerprint(key), sessionID: sessionID, started: .now,
            awaiting: .file)
        try saveBeforeSubmission(entry)
        transcribing.insert(reference)
    }

    func prepareJob(for reference: UUID) throws {
        try Task.checkCancellation()
        guard var entry = entries[reference] else {
            throw DictationError("The Soniox cleanup record is missing.")
        }
        entry.awaiting = .job
        try saveBeforeSubmission(entry)
    }

    private func saveBeforeSubmission(_ entry: Entry) throws {
        do { try persist(entry) } catch {
            throw DictationError(
                "Could not save the Soniox cleanup record before sending the request.")
        }
        entries[entry.reference] = entry
    }

    func resolve(_ kind: SonioxResource, id: UUID?, for reference: UUID) async {
        guard var entry = entries[reference] else { return }
        entry.resolve(kind, ids: id.map { [$0] } ?? [])
        await remember(entry)
    }

    private func remember(_ entry: Entry) async {
        entries[entry.reference] = entry
        do { try persist(entry) } catch {
            await report(
                "Could not update the Soniox cleanup record. The original tracking reference is retained.",
                entry.sessionID)
        }
    }

    func finish(operation: UUID, key: String, http: TranscriptionHTTP) async {
        guard transcribing.remove(operation) != nil else { return }
        await remove(operation: operation, key: key, http: http)
    }

    func resume(key readKey: @Sendable () async throws -> String, http: TranscriptionHTTP) async {
        do { try restore() } catch {
            await report("Could not read all pending Soniox cleanup records.", nil)
        }
        let pending = entries.values.filter {
            !transcribing.contains($0.reference) && !deleting.contains($0.reference)
        }
        guard !pending.isEmpty else { return }
        let key: String
        do { key = try await readKey() } catch {
            let sessions = Set(pending.map(\.sessionID))
            for session in sessions {
                await report("Could not access the Soniox key. Cleanup is pending.", session)
            }
            return
        }
        guard !key.isEmpty else { return }
        let credential = fingerprint(key)
        for entry in pending where entry.credential == credential {
            await remove(operation: entry.reference, key: key, http: http)
        }
    }

    private func remove(operation: UUID, key: String, http: TranscriptionHTTP) async {
        guard var entry = entries[operation], !transcribing.contains(operation),
            deleting.insert(operation).inserted
        else { return }
        defer { deleting.remove(operation) }
        let remote = SonioxResources(key: key, http: http, delays: retryDelays)
        var kind = SonioxResource.file
        do {
            if let awaiting = entry.awaiting {
                kind = awaiting
                // The service expires both files and transcriptions after 30 days.
                let expired = Date.now.timeIntervalSince(entry.started) >= 30 * 24 * 60 * 60
                let ids = try await remote.discover(
                    awaiting, reference: entry.reference, expired: expired)
                entry.resolve(awaiting, ids: ids)
                await remember(entry)
            }
            kind = .job
            for id in entry.jobs { try await remote.delete(.job, id: id) }
            kind = .file
            for id in entry.files { try await remote.delete(.file, id: id) }
        } catch {
            await report(failure(for: kind, error: error), entry.sessionID)
            return
        }
        do {
            if let directory {
                try FileManager.default.removeItem(at: location(of: operation, in: directory))
            }
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // The remote resources and their local record are already gone.
        } catch {
            await report(
                "Soniox cleanup succeeded, but its local record could not be removed.",
                entry.sessionID)
            return
        }
        entries.removeValue(forKey: operation)
    }

    private func failure(for kind: SonioxResource, error: Error) -> DiagnosticMessage {
        let code: DiagnosticMessage
        if let failure = error as? TranscriptionHTTP.Failure {
            code = " (HTTP \(failure.status))"
        } else if let failure = error as? URLError {
            code = " (network error \(failure.errorCode))"
        } else {
            code = ""
        }
        return
            "Could not confirm deletion of the Soniox \(kind.description)\(code). Cleanup is pending."
    }

    private func persist(_ entry: Entry) throws {
        guard let directory else { return }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(entry).write(
            to: location(of: entry.reference, in: directory), options: .atomic)
    }

    private func restore() throws {
        guard let directory else { return }
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return }
        var unreadable = false
        for url in urls where url.pathExtension == "json" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                entries[id] == nil
            else { continue }
            do {
                let data = try Data(contentsOf: url)
                let entry = try decode(data)
                guard entry.reference == id else { throw CocoaError(.fileReadCorruptFile) }
                entries[id] = entry
            } catch { unreadable = true }
        }
        if unreadable { throw CocoaError(.fileReadCorruptFile) }
    }

    private func decode(_ data: Data) throws -> Entry {
        let decoder = JSONDecoder()
        if let entry = try? decoder.decode(Entry.self, from: data) { return entry }
        let legacy = try decoder.decode(LegacyEntry.self, from: data)
        return Entry(
            reference: legacy.file, credential: legacy.credential, sessionID: nil,
            started: .distantPast,
            awaiting: nil, files: [legacy.file], jobs: legacy.job.map { [$0] } ?? [])
    }

    private func location(of operation: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(operation.uuidString).appendingPathExtension("json")
    }

    private func fingerprint(_ key: String) -> String {
        // A 404 from a different Soniox project says nothing about the owner's resource.
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
