import Foundation

extension DictationController {
    enum HistoryOutcome {
        case transcript(String)
        case unrecognized(URL, Error)
    }

    /// The write syncs to disk on the main actor, so a foreground dictation runs it after the paste.
    func historySave(of text: String, for current: DictationAttempt) -> () -> Void {
        { [weak self] in
            guard !text.allSatisfy(\.isWhitespace), let run = current.run else { return }
            self?.saveHistory(current, duration: run.duration, outcome: .transcript(text))
        }
    }

    func saveHistory(_ current: DictationAttempt, duration: TimeInterval, outcome: HistoryOutcome) {
        var entry = HistoryEntry(
            id: current.id, date: current.started, duration: duration,
            providerID: current.provider.id,
            languages: current.options.languages, terms: current.options.terms,
            message: "")
        do {
            switch outcome {
            case .transcript(let text):
                entry.transcript = text
                try history.saveTranscript(entry)
            case .unrecognized(let file, let error):
                entry.message = ErrorHistory.safeMessage(for: error)
                try history.save(entry, audio: file)
            }
        } catch {
            errors.record(source: "History storage", error: error, session: current.id)
        }
    }

    func retryHistory(_ entry: HistoryEntry) async {
        await history.retry(entry) { file in
            guard let provider = self.providers.first(where: { $0.id == entry.providerID }) else {
                throw DictationError("The original transcription provider is unavailable.")
            }
            guard let keys = self.keys else {
                throw DictationError("Complete setup before retrying this dictation.")
            }
            try await keys.revalidate(for: provider.id).get()
            let key = try keys.read(for: provider.id)
            guard !key.isEmpty else {
                throw DictationError("Add your \(provider.name) API key in Settings.")
            }
            let options = TranscriptionOptions(
                languages: entry.languages, terms: entry.terms, sessionID: entry.id)
            let transcribe: @MainActor @Sendable () async throws -> String = {
                if let limit = provider.maxRecordingBytes,
                    let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                    size > limit
                {
                    return try await TranscriptionRun.retranscribe(file: file) {
                        try await provider.start(key: key, options: options)
                    }
                }
                guard entry.duration >= provider.minimumFileDuration else {
                    throw DictationError("The recording is too short to transcribe.")
                }
                return try await provider.transcribe(file: file, key: key, options: options)
            }
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { try await transcribe() }
                group.addTask {
                    try await Task.sleep(for: TranscriptionRun.recordedTimeout)
                    throw DictationError("Recorded transcription timed out.")
                }
                defer { group.cancelAll() }
                guard let text = try await group.next() else { throw CancellationError() }
                return text
            }
        }
    }
}
