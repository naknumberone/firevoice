import Foundation
import SQLite3
import Testing

@testable import FireVoice

@MainActor
struct DictationHistoryTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var directory: URL { root.appending(path: "History") }
        var source: URL { root.appending(path: "source.wav") }
        let bytes = Data([0x52, 0x49, 0x46, 0x46, 0x00, 0xFF])

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try bytes.write(to: source)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: source.path)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func entry(date: Date = .now) -> HistoryEntry {
            HistoryEntry(
                id: UUID(), date: date, duration: 12.5, providerID: "openai",
                languages: ["ru", "en"], terms: ["SwiftUI"], message: "Request failed")
        }
    }

    @Test func restartRestoresPrivateAudioAndMetadataNewestFirst() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let older = fixture.entry(date: .distantPast)
        let newer = fixture.entry()
        var completed = fixture.entry(date: newer.date.addingTimeInterval(-12))
        completed.transcript = "A regular successful dictation."
        try store.saveTranscript(completed)
        try store.save(newer, audio: fixture.source)
        try store.save(older, audio: fixture.source)
        try FileManager.default.removeItem(at: fixture.source)

        let reopened = DictationHistory(directory: fixture.directory)
        #expect(reopened.entries.map(\.id) == [newer.id, completed.id, older.id])
        #expect(reopened.entries[1].transcript == "A regular successful dictation.")
        #expect(reopened.entries[1].terms.isEmpty && reopened.entries[1].languages.isEmpty)
        #expect(reopened.entries[1].message.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reopened.audioURL(for: completed).path))
        let entry = try #require(reopened.entries.first)
        #expect(entry.date == newer.date)
        #expect(entry.duration == 12.5 && entry.providerID == "openai")
        #expect(entry.languages == ["ru", "en"] && entry.terms == ["SwiftUI"])
        #expect(entry.message == "Request failed" && entry.transcript == nil)
        #expect(try Data(contentsOf: reopened.audioURL(for: entry)) == fixture.bytes)
        let files = try #require(
            FileManager.default.enumerator(at: fixture.directory, includingPropertiesForKeys: nil))
        let paths = [fixture.directory] + files.allObjects.compactMap { $0 as? URL }
        for file in paths {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
            #expect(permissions.intValue & 0o077 == 0)
        }
    }

    @Test func retryPersistsTextBeforeRemovingAudioAndRestartFinishesCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        try store.save(entry, audio: fixture.source)
        let audio = store.audioURL(for: entry)

        await store.retry(entry) { file in
            let contents = try Data(contentsOf: file)
            #expect(contents == fixture.bytes)
            return "Готово!"
        }
        #expect(store.entries.first?.transcript == "Готово!")
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        try fixture.bytes.write(to: audio)
        let reopened = DictationHistory(directory: fixture.directory)
        #expect(reopened.entries.first?.transcript == "Готово!")
        #expect(!FileManager.default.fileExists(atPath: audio.path))
        await reopened.retry(entry) { _ in
            Issue.record("A completed recording was submitted again")
            return ""
        }
        reopened.delete(entry)
        #expect(DictationHistory(directory: fixture.directory).entries.isEmpty)
    }

    @Test func failedOrEmptyRetryKeepsOriginalAndPersistsSafeError() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        try store.save(entry, audio: fixture.source)
        await store.retry(entry) { _ in " \n " }
        #expect(store.entries.first?.transcript == nil)
        #expect(store.entries.first?.message != entry.message)
        await store.retry(entry) { _ in throw URLError(.timedOut) }
        #expect(store.entries.first?.message == "The transcription request timed out.")
        await store.retry(entry) { _ in throw URLError(.networkConnectionLost) }
        #expect(store.entries.first?.message == "The network connection was lost.")
        await store.retry(entry) { _ in throw URLError(.notConnectedToInternet) }
        #expect(store.entries.first?.message == "There is no internet connection.")
        await store.retry(entry) { _ in
            throw TranscriptionHTTP.Failure(status: 401, errorDescription: "private server reply")
        }
        let reopened = DictationHistory(directory: fixture.directory)
        let pending = try #require(reopened.entries.first)
        #expect(pending.transcript == nil)
        #expect(
            pending.message.contains("401") && !pending.message.contains("private server reply"))
        #expect(try Data(contentsOf: reopened.audioURL(for: pending)) == fixture.bytes)
        reopened.delete(pending)
        #expect(!FileManager.default.fileExists(atPath: reopened.audioURL(for: pending).path))
        #expect(DictationHistory(directory: fixture.directory).entries.isEmpty)
    }

    @Test func restartKeepsAudioWhenStoredTranscriptIsEmpty() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        try store.save(entry, audio: fixture.source)
        let audio = store.audioURL(for: entry)
        var connection: OpaquePointer?
        try #require(
            sqlite3_open(fixture.directory.appending(path: "history.sqlite").path, &connection)
                == SQLITE_OK
        )
        defer { sqlite3_close(connection) }
        try #require(
            sqlite3_exec(
                connection, "UPDATE dictations SET transcript = '  ', retry = NULL", nil, nil, nil)
                == SQLITE_OK)

        let reopened = DictationHistory(directory: fixture.directory)
        #expect(reopened.entries.first?.transcript == nil)
        #expect(try Data(contentsOf: audio) == fixture.bytes)
    }

    @Test func concurrentActionsCannotDeleteOrResubmitAnActiveRecording() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        try store.save(entry, audio: fixture.source)
        await store.retry(entry) { file in
            #expect(store.retrying.contains(entry.id))
            store.delete(entry)
            await store.retry(entry) { _ in
                Issue.record("The same recording was submitted twice")
                return "duplicate"
            }
            let contents = try Data(contentsOf: file)
            #expect(contents == fixture.bytes)
            return "Recovered"
        }
        #expect(store.retrying.isEmpty)
        #expect(store.entries.first?.transcript == "Recovered")
    }

    @Test func failureToCommitTranscriptPreservesPendingRecording() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        try store.save(entry, audio: fixture.source)
        let offline = fixture.root.appending(path: "offline")
        await store.retry(entry) { _ in
            try FileManager.default.moveItem(at: fixture.directory, to: offline)
            return "Recovered"
        }
        #expect(store.storageError != nil)
        #expect(store.entries.first?.transcript == nil)
        try FileManager.default.moveItem(at: offline, to: fixture.directory)
        let reopened = DictationHistory(directory: fixture.directory)
        #expect(reopened.entries.first?.transcript == nil)
        #expect(try Data(contentsOf: reopened.audioURL(for: entry)) == fixture.bytes)
    }

    @Test func failedSaveCanBeRetriedWithoutLeavingAPartialRecording() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        #expect(throws: (any Error).self) {
            try store.save(entry, audio: fixture.root.appending(path: "missing.wav"))
        }
        #expect(store.storageError != nil)
        #expect(DictationHistory(directory: fixture.directory).entries.isEmpty)
        try store.save(entry, audio: fixture.source)
        #expect(store.storageError == nil)
        #expect(DictationHistory(directory: fixture.directory).entries == [entry])
    }

    @Test func completedDictationRequiresANonemptyTranscript() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let history = DictationHistory(directory: fixture.directory)
        var entry = fixture.entry()
        entry.transcript = " \n "
        #expect(throws: (any Error).self) { try history.saveTranscript(entry) }
        #expect(DictationHistory(directory: fixture.directory).entries.isEmpty)
    }

    @Test func pagingIncludesTiedTimestampsAndNewlyInsertedDictationsExactlyOnce() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let date = Date()
        let history = DictationHistory(directory: fixture.directory, pageSize: 2)
        var ids = Set<UUID>()
        for _ in 0..<4 {
            var entry = fixture.entry(date: date)
            entry.transcript = "An earlier dictation"
            try history.saveTranscript(entry)
            ids.insert(entry.id)
        }
        let reopened = DictationHistory(directory: fixture.directory, pageSize: 2)
        #expect(reopened.entries.count == 2 && reopened.hasOlder)
        var newest = fixture.entry(date: date.addingTimeInterval(1))
        newest.transcript = "Latest dictation"
        try reopened.saveTranscript(newest)
        ids.insert(newest.id)
        #expect(reopened.entries.first?.id == newest.id)
        reopened.loadOlder()
        #expect(reopened.entries.count == 4 && reopened.hasOlder)
        reopened.loadOlder()
        #expect(reopened.entries.count == 5 && !reopened.hasOlder)
        #expect(Set(reopened.entries.map(\.id)) == ids)
    }

    @Test func restartIndexesDurableAudioAfterInterruptedInsert() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let history = DictationHistory(directory: fixture.directory)
        let entry = fixture.entry()
        try history.save(entry, audio: fixture.source)
        let source = try FileManager.default.attributesOfItem(atPath: fixture.source.path)
        let saved = try FileManager.default.attributesOfItem(
            atPath: history.audioURL(for: entry).path)
        #expect(source[.systemFileNumber] as? NSNumber == saved[.systemFileNumber] as? NSNumber)

        var connection: OpaquePointer?
        try #require(
            sqlite3_open(fixture.directory.appending(path: "history.sqlite").path, &connection)
                == SQLITE_OK)
        defer { sqlite3_close(connection) }
        try #require(sqlite3_exec(connection, "DELETE FROM dictations", nil, nil, nil) == SQLITE_OK)
        try FileManager.default.removeItem(at: fixture.source)

        let reopened = DictationHistory(directory: fixture.directory)
        #expect(reopened.entries == [entry])
        #expect(try Data(contentsOf: reopened.audioURL(for: entry)) == fixture.bytes)
        reopened.delete(entry)
        #expect(DictationHistory(directory: fixture.directory).entries.isEmpty)
    }
}
