import Foundation

@MainActor
final class DictationAttempt {
    let id = UUID()
    let started = Date.now
    let provider: any TranscriptionProvider
    let livePolicy: LivePolicy
    let options: TranscriptionOptions
    let microphone: any MicrophoneInput
    var audio: AsyncThrowingStream<Data, Error>?
    private var apiKey = ""
    var captureError: Error?
    private(set) var run: TranscriptionRun?
    var delivery: Task<Void, Never>?
    private var soundWait: Task<Void, Never>?
    var insertion: TextInsertion?
    var preview = ""
    let trace: DictationTrace
    var hasShownWords = false
    var handsFree = false
    var stopping = false
    var usesLive: Bool { livePolicy.usesLive(handsFree: handsFree) }

    var presentation: DictationContent? {
        if usesLive && hasShownWords {
            return preview.allSatisfy(\.isWhitespace) ? nil : .livePreview(preview)
        }
        // Speech is lost until the microphone delivers sound, so the panel appears only then.
        guard microphone.meter.hasSound else { return nil }
        return stopping ? .processing : .recording(microphone.meter)
    }

    init(
        provider: any TranscriptionProvider, livePolicy: LivePolicy, terms: [String],
        input: any MicrophoneInput,
        trace: DictationTrace
    ) {
        self.trace = trace.forSession(id)
        self.microphone = input
        self.provider = provider
        self.livePolicy = livePolicy
        options = TranscriptionOptions(languages: ["ru", "en"], terms: terms, sessionID: id)
    }

    func present(on panel: any DictationPresenting) {
        if let presentation {
            panel.show(presentation)
        } else {
            panel.hide()
        }
    }

    /// Shows the panel once the microphone delivers sound, unless another attempt owns the
    /// panel by then.
    func presentWhenSoundArrives(
        on panel: any DictationPresenting,
        while isForeground: @escaping @MainActor (DictationAttempt) -> Bool
    ) {
        guard !microphone.meter.hasSound, soundWait == nil else { return }
        soundWait = Task { [weak self, weak panel, meter = microphone.meter] in
            await meter.waitForSound()
            guard let self, let panel, isForeground(self) else { return }
            present(on: panel)
        }
    }

    func startCapture(key readKey: @autoclosure () throws -> String?) throws {
        let key = try SourcedFailure.tracking("Keychain", readKey)
        guard let key, !key.isEmpty else {
            throw SourcedFailure(
                "Transcription settings",
                DictationError("Add your \(provider.name) API key in Settings."))
        }
        if let issue = options.terms.lazy.compactMap(provider.termIssue(for:)).first {
            throw SourcedFailure(
                "Dictionary", DictationError("\(issue) Edit the marked terms in Dictionary."))
        }
        apiKey = key
        audio = try SourcedFailure.tracking("Microphone") {
            try microphone.start(sampleRate: provider.sampleRate)
        }
    }

    func cancel() {
        microphone.stop()
        soundWait?.cancel()
        run?.cancel()
        delivery?.cancel()
    }

    func transcribe(_ audio: AsyncThrowingStream<Data, Error>, with run: TranscriptionRun) {
        self.run = run
        let input: TranscriptionRun.Input
        if usesLive {
            input = .live(sampleRate: provider.sampleRate)
        } else {
            input = .recorded(
                sampleRate: provider.sampleRate, maxFileBytes: provider.maxRecordingBytes,
                minimumFileDuration: provider.minimumFileDuration,
                transcribe: { [provider, apiKey, options] file in
                    try await provider.transcribe(file: file, key: apiKey, options: options)
                })
        }
        run.start(audio: audio, input: input) { [provider, apiKey, options] in
            try await provider.start(key: apiKey, options: options)
        }
    }
}
