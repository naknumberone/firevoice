import SnapshotTesting
import SwiftUI
import Testing

@testable import FireVoice

@MainActor
struct HistorySnapshotTests {
    private let start = Date(timeIntervalSince1970: 1_796_469_240)

    @Test(arguments: [false, true])
    func historyInSettings(dark: Bool) async throws {
        let store = DictationHistory()
        try store.saveTranscript(
            HistoryEntry(
                id: UUID(), date: start, duration: 7, providerID: "soniox", languages: ["en"],
                terms: [], message: "", transcript: "Please add oat milk and coffee to the list."))
        let recovered = try await saveRecording(
            to: store, minutesAgo: 48, duration: 32, provider: "OpenAI",
            error: TranscriptionHTTP.Failure(status: 503, errorDescription: nil))
        await store.retry(recovered) { _ in
            "I moved tomorrow’s design review to the afternoon so everyone can join after lunch."
        }
        let retrying = try await saveRecording(
            to: store, minutesAgo: 12, duration: 61, provider: "Soniox",
            error: URLError(.networkConnectionLost))
        _ = try await saveRecording(
            to: store, minutesAgo: 5, duration: 18, provider: "OpenAI",
            error: URLError(.timedOut)
        )
        let gate = AsyncStream<Void>.makeStream()
        let retry = Task {
            await store.retry(retrying) { _ in
                for await _ in gate.stream {}
                return "Done"
            }
        }
        defer { gate.continuation.finish() }
        try await waitFor { store.retrying.contains(retrying.id) }
        try snapshot(store, dark: dark)
        gate.continuation.finish()
        await retry.value
    }

    private func snapshot(_ store: DictationHistory, dark: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        let controller = DictationController(settings: settings, history: store)
        let size = NSSize(width: 710, height: 628)
        let view = SettingsView(settings: settings, controller: controller, initialPage: .history)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.timeZone, try #require(TimeZone(secondsFromGMT: 0)))
            .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame.size = size
        host.layoutSubtreeIfNeeded()
        assertSnapshot(
            of: host, as: .image, named: dark ? "dark" : "light", testName: "historyInSettings")
    }

    private func saveRecording(
        to store: DictationHistory, minutesAgo: Double, duration: Double,
        provider: String, error: Error
    ) async throws -> HistoryEntry {
        let audio = try WaveRecording(sampleRate: 8_000)
        try await audio.append(Data(repeating: 1, count: Int(duration) * 16_000))
        _ = try await audio.finish()
        let entry = HistoryEntry(
            id: UUID(), date: start.addingTimeInterval(-minutesAgo * 60),
            duration: duration, providerID: provider.lowercased(), languages: ["en"], terms: [],
            message: ErrorHistory.safeMessage(for: error))
        try withExtendedLifetime(audio) { try store.save(entry, audio: audio.url) }
        return entry
    }
}
