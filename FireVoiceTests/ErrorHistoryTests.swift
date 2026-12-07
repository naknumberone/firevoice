import AppKit
import SQLite3
import Testing

@testable import FireVoice

@MainActor
struct ErrorHistoryTests {
    @Test func defaultHistoryIsIsolatedAndPreservesTheDiagnostic() throws {
        let history = ErrorHistory()
        let message: DiagnosticMessage = "Ошибка\nDetails: \"A\0B\""
        history.record(source: "Audio", message: message)
        #expect(!history.storageUnavailable)
        #expect(try #require(history.entries.first).message == message.text)
        #expect(ErrorHistory().entries.isEmpty)
    }

    @Test func olderHistoryOpensWithItsOriginalMessage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var database: OpaquePointer?
        try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
        let oldSchema = """
            CREATE TABLE errors(id INTEGER PRIMARY KEY, timestamp REAL, source TEXT, message TEXT);
            INSERT INTO errors VALUES(1, 0, 'Keyboard', 'Earlier failure');
            """
        let seeded = sqlite3_exec(database, oldSchema, nil, nil, nil)
        sqlite3_close(database)
        try #require(seeded == SQLITE_OK)

        let entries = ErrorHistory(databaseURL: url).entries
        let old = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(old.message == "Earlier failure")
        #expect(old.session == nil)
        #expect(old.environment == nil)
    }

    @Test func aNewFailureSharesItsSessionWithTheRedactedSystemLog() throws {
        let log = DiagnosticCapture()
        let history = ErrorHistory(trace: log.trace)
        let session = UUID()
        let privateText = "sensitive server reply"
        history.record(
            source: "OpenAI",
            error: TranscriptionHTTP.Failure(status: 401, errorDescription: privateText),
            session: session)
        let entries = history.entries
        #expect(entries.first?.environment == ErrorEntry.currentEnvironment)
        let details = try #require(entries.first).supportDetails
        #expect(details.contains(session.uuidString) && details.contains("401"))
        #expect(!details.contains(privateText))
        let event = try #require(log.entries.first)
        #expect(log.entries.count == 1 && event.level == .error)
        #expect(event.session == session && event.text == "OpenAI: HTTP 401")
    }

    @Test func corruptDatabaseLogsItsSQLiteCodeOnceWithoutTheFileContents() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 65, count: 100).write(to: url)
        let log = DiagnosticCapture()
        let history = ErrorHistory(databaseURL: url, trace: log.trace)
        history.retry()
        #expect(history.storageUnavailable)
        #expect(log.entries.map(\.text) == ["history.storageUnavailable SQLite=\(SQLITE_NOTADB)"])
    }

    @Test func restartRestoresEveryOccurrence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("errors.sqlite")
        let first = ErrorHistory(databaseURL: url)
        let started = Date.now
        first.record(source: "Audio", message: "Same failure")
        first.record(source: "Audio", message: "Same failure")
        first.record(source: "Transcription", message: "Request failed")
        let latest = try #require(first.entries.first)

        let reopened = ErrorHistory(databaseURL: url)
        #expect(reopened.entries.first == latest)
        #expect(latest.source == "Transcription")
        #expect(latest.timestamp >= started && latest.timestamp <= Date.now)
        #expect(
            reopened.entries.map(\.message) == ["Request failed", "Same failure", "Same failure"])
        #expect(Set(reopened.entries.map(\.id)).count == 3)
    }

    @Test func olderButtonDisplaysThePreviousPageAndNewerIncludesRecentErrors() async throws {
        let history = ErrorHistory(pageSize: 1)
        history.record(source: "Audio", message: "Earlier failure")
        let older = try #require(history.entries.first)
        history.record(source: "OpenAI", message: "Recent failure")
        let recent = try #require(history.entries.first)
        let screen = HostedControls(ErrorsView(history: history))
        defer { screen.close() }
        _ = try await screen.element("errors.message.\(recent.id)")
        try await screen.press("errors.older")
        _ = try await screen.element("errors.message.\(older.id)")
        #expect(history.entries == [older])
        #expect(!history.hasOlder)
        history.record(source: "Audio", message: "Newest failure")
        #expect(history.entries == [older])
        try await screen.press("errors.newer")
        #expect(history.entries.map(\.message) == ["Newest failure"])
        #expect(!history.hasNewer)
    }

    @Test func copyingTheSecondRowWritesItsOwnSupportDetails() async throws {
        let history = ErrorHistory()
        history.record(source: "Audio", message: "Older failure", session: UUID())
        history.record(source: "OpenAI", message: "Recent failure", session: UUID())
        try #require(history.entries.count == 2)
        let selected = history.entries[1]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let screen = HostedControls(ErrorsView(history: history, pasteboard: board))
        defer { screen.close() }
        try await screen.press("errors.copy.\(selected.id)")
        #expect(board.string(forType: .string) == selected.supportDetails)
    }

    @Test func blockedOnboardingOpensItsRecordedFailure() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = DictationController(settings: VoiceSettings(defaults: defaults))
        let flow = OnboardingFlow(
            controller: controller, defaults: defaults, keys: TestKeychain().makeStore()
        ) {
            PermissionStatus(microphone: .denied, accessibility: false)
        }
        flow.begin()
        try #require(flow.step == .microphone)
        controller.errors.record(source: "Microphone", message: "Permission denied")
        let failure = try #require(controller.errors.entries.first)
        let screen = HostedControls(FirstLaunchContent(flow: flow, controller: controller))
        defer { screen.close() }
        try await screen.press("onboarding.errors")
        let sheet = try await screen.sheet()
        _ = try await screen.element("errors.message.\(failure.id)", in: sheet)
    }

    @Test func unavailableStorageKeepsErrorsVisibleAndSavesThemAfterRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory)
        let url = directory.appendingPathComponent("errors.sqlite")
        let history = ErrorHistory(databaseURL: url)
        history.record(source: "Audio", message: "First")
        history.record(source: "Transcription", message: "Second")
        #expect(history.storageUnavailable)
        #expect(history.entries.map(\.message) == ["Second", "First"])

        let screen = HostedControls(ErrorsView(history: history))
        defer { screen.close() }
        _ = try await screen.element("errors.retry")
        try FileManager.default.removeItem(at: directory)
        try await screen.press("errors.retry")
        try #require(!history.storageUnavailable)
        history.retry()
        #expect(!history.storageUnavailable)
        let reopened = ErrorHistory(databaseURL: url)
        #expect(reopened.entries.map(\.message) == ["Second", "First"])
    }
}
