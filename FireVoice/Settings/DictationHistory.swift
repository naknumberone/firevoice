import Combine
import Foundation

struct HistoryEntry: Codable, Equatable, Identifiable {
    let id: UUID
    let date: Date
    let duration: TimeInterval
    let providerID: String
    let languages: [String]
    let terms: [String]
    var message: String
    var transcript: String?

    fileprivate func completed(with text: String) throws -> HistoryEntry {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationError("The transcription service returned no text.")
        }
        return HistoryEntry(
            id: id, date: date, duration: duration, providerID: providerID,
            languages: [], terms: [], message: "", transcript: text)
    }

    fileprivate func isNewer(than other: HistoryEntry) -> Bool {
        date != other.date ? date > other.date : id.uuidString > other.id.uuidString
    }
}

@MainActor
final class DictationHistory: ObservableObject {
    @Published private(set) var entries: [HistoryEntry] = []
    @Published private(set) var retrying: Set<UUID> = []
    @Published private(set) var hasOlder = false
    @Published private(set) var storageError: String?
    private let directory: URL
    private let temporary: Bool
    private let recordings: HistoryRecordings
    private let pageSize: Int
    private var visibleLimit: Int
    private var database: HistoryDatabase?

    convenience init(directory: URL, pageSize: Int = 50) {
        self.init(directory: directory, temporary: false, pageSize: pageSize)
    }

    convenience init() {
        self.init(
            directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            temporary: true, pageSize: 50)
    }

    private init(directory: URL, temporary: Bool, pageSize: Int) {
        self.directory = directory
        self.temporary = temporary
        recordings = HistoryRecordings(directory: directory)
        self.pageSize = max(1, pageSize)
        visibleLimit = self.pageSize
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            _ = try openDatabase()
        } catch {
            storageError = "History could not finish loading saved dictations."
        }
    }

    deinit {
        if temporary { try? FileManager.default.removeItem(at: directory) }
    }

    func audioURL(for entry: HistoryEntry) -> URL {
        recordings.audio(for: entry.id)
    }

    func save(_ entry: HistoryEntry, audio: URL) throws {
        try insert(entry, audio: audio)
    }

    func saveTranscript(_ entry: HistoryEntry) throws {
        try insert(entry.completed(with: entry.transcript ?? ""), audio: nil)
    }

    private func insert(_ entry: HistoryEntry, audio: URL?) throws {
        do {
            let database = try openDatabase()
            guard try database.read(id: entry.id) == nil else { return }
            if let audio {
                try database.transaction {
                    try recordings.stage(entry, source: audio)
                    try database.write(entry, inserting: true)
                }
            } else {
                try database.write(entry, inserting: true)
            }
            let index = entries.firstIndex(where: { entry.isNewer(than: $0) }) ?? entries.endIndex
            entries.insert(entry, at: index)
            if entries.count > visibleLimit {
                entries.removeLast()
                hasOlder = true
            }
            storageError = nil
        } catch {
            storageError = "The dictation could not be saved to History."
            throw error
        }
    }

    func retry(_ entry: HistoryEntry, transcribe: @MainActor (URL) async throws -> String) async {
        guard var current = entries.first(where: { $0.id == entry.id }), current.transcript == nil,
            retrying.insert(entry.id).inserted
        else { return }
        defer { retrying.remove(entry.id) }

        do {
            let audio = audioURL(for: current)
            guard FileManager.default.fileExists(atPath: audio.path) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            let text = try await transcribe(audio)
            try Task.checkCancellation()
            current = try current.completed(with: text)
        } catch {
            current.message = ErrorHistory.safeMessage(for: error)
        }

        do {
            // SQLite commits the transcript before the only copy of the recording is unlinked.
            try openDatabase().write(current, inserting: false)
            if let index = entries.firstIndex(where: { $0.id == current.id }) {
                entries[index] = current
            }
            if current.transcript != nil { try recordings.remove(for: current.id) }
            storageError = nil
        } catch {
            storageError = "History could not finish updating this dictation."
        }
    }

    func delete(_ entry: HistoryEntry) {
        guard !retrying.contains(entry.id) else { return }
        do {
            let database = try openDatabase()
            try database.transaction {
                try recordings.forgetMarker(for: entry.id)
                try database.delete(id: entry.id)
            }
            entries.removeAll { $0.id == entry.id }
            try recordings.remove(for: entry.id)
            if hasOlder && entries.count < visibleLimit {
                try appendPage(limit: visibleLimit - entries.count)
            }
            storageError = nil
        } catch {
            storageError = "History could not finish deleting this dictation."
        }
    }

    func loadOlder() {
        guard hasOlder else { return }
        do {
            try appendPage(limit: pageSize)
            visibleLimit += pageSize
            storageError = nil
        } catch {
            storageError = "Older dictations could not be loaded."
        }
    }

    private func appendPage(limit: Int) throws {
        let rows = try openDatabase().read(before: entries.last, limit: limit + 1)
        entries.append(contentsOf: rows.prefix(limit))
        hasOlder = rows.count > limit
    }

    private func openDatabase() throws -> HistoryDatabase {
        if let database { return database }
        let opened = try HistoryDatabase(directory: directory)
        do {
            try opened.transaction { try recordings.reconcile(with: opened) }
        } catch {
            storageError = "History could not finish restoring some recordings."
        }
        let rows = try opened.read(before: nil, limit: pageSize + 1)
        entries = Array(rows.prefix(pageSize))
        hasOlder = rows.count > pageSize
        database = opened
        return opened
    }
}
