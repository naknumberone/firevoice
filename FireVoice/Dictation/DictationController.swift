import AppKit
import Carbon.HIToolbox
import Combine

@MainActor
final class DictationController {
    let settings: VoiceSettings
    let errors: ErrorHistory
    let history: DictationHistory
    var selectedProvider: (any TranscriptionProvider)? {
        providers.first { $0.id == settings.providerID }
    }
    let providers: [any TranscriptionProvider]
    let panel: any DictationPresenting
    private let makeMicrophone: () -> any MicrophoneInput
    let trace: DictationTrace
    private let secureInput: () -> Bool
    private let captureInsertion: () throws -> TextInsertion?
    private var candidate: DictationAttempt?
    private var attempt: DictationAttempt?
    private var finishingInHistory: [UUID: DictationAttempt] = [:]
    lazy var keyboard = ActivationMonitor(
        settings: settings, trace: trace, secureInput: secureInput,
        canDismiss: { [weak self] in self?.attempt != nil || self?.panel.isVisible == true },
        onTimeout: { [weak self] in
            guard let self else { return }
            let session = attempt?.id ?? candidate?.id
            Task { @MainActor in
                errors.record(
                    source: "Keyboard shortcut",
                    message: "macOS interrupted the keyboard shortcut after a timeout.",
                    session: session)
            }
        },
        onInstallFailure: { [weak self] in
            self?.errors.record(
                source: "Keyboard shortcut",
                message: "FireVoice could not start listening for the keyboard shortcut.")
        },
        onAction: { [weak self] in self?.handle($0) })

    private var configurationChanges: AnyCancellable?
    private var providerSelection: AnyCancellable?
    private(set) var keys: ProviderKey?
    private var pendingProvider: String?
    private var keyOperations = 0
    var keyAccessFailed: ((Error) -> Void)?
    private var preparation: Task<Void, Never>?
    private(set) var inputAvailable = false

    init(
        settings: VoiceSettings = VoiceSettings(),
        errors: ErrorHistory = ErrorHistory(),
        history: DictationHistory = DictationHistory(),
        cleanupDirectory: URL? = nil,
        providers: [any TranscriptionProvider]? = nil,
        panel: any DictationPresenting = DictationPanel(),
        microphone: @escaping () -> any MicrophoneInput = { MicrophoneCapture() },
        secureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        trace: DictationTrace = .standard,
        insertion: @escaping () throws -> TextInsertion? = { try .capture() }
    ) {
        self.trace = trace
        self.settings = settings
        self.errors = errors
        self.history = history
        self.providers =
            providers ?? [
                SonioxProvider(
                    cleanup: SonioxCleanup(directory: cleanupDirectory) { message, session in
                        await errors.record(source: "Soniox", message: message, session: session)
                    }), OpenAIProvider()
            ]
        self.panel = panel
        self.secureInput = secureInput
        makeMicrophone = microphone
        captureInsertion = insertion
    }

    func handle(_ action: ActivationGesture.Action) {
        defer { prepareWhenIdle() }
        let gestureTrace = candidate?.trace ?? attempt?.trace ?? trace
        switch action {
        case .arm: arm()
        case .hold:
            gestureTrace.record("gesture.hold")
            activate(handsFree: false)
        case .handsFree:
            gestureTrace.record("gesture.handsFree")
            activate(handsFree: true)
        case .finish:
            gestureTrace.record("gesture.finish")
            finish()
        case .dismiss:
            gestureTrace.record("gesture.dismiss")
            candidate?.microphone.stop()
            candidate = nil
            cancelActive()
            panel.hide()
        case .cancel:
            gestureTrace.record("gesture.cancel")
            if let candidate {
                candidate.microphone.stop()
                self.candidate = nil
            } else if attempt?.stopping != true {
                cancelActive()
            }
        }
    }

    private func permitsCapture() -> Bool {
        guard secureInput() else { return true }
        if candidate != nil || attempt != nil { handle(.dismiss) }
        return false
    }

    private func arm() {
        guard keyOperations == 0, pendingProvider == nil, permitsCapture() else { return }
        candidate?.microphone.stop()
        guard let provider = selectedProvider else {
            return
        }
        let current = DictationAttempt(
            provider: provider, livePolicy: settings.livePolicy, terms: settings.terms,
            input: makeMicrophone(), trace: trace)
        current.trace.record("attempt.armed provider=\(provider.name)")
        candidate = current
        do {
            current.insertion = try captureInsertion()
            guard permitsCapture() else { return }
            try current.startCapture(key: keys?.read(for: provider.id))
            current.trace.record("audio.started")
        } catch {
            current.trace.record("attempt.startFailed code=\((error as NSError).code)")
            current.captureError = error
        }
    }

    private func activate(handsFree: Bool) {
        guard permitsCapture() else { return }
        if let candidate {
            if let previous = attempt, previous.stopping, previous.delivery == nil {
                finishingInHistory[previous.id] = previous
            } else {
                cancelActive()
            }
            attempt = candidate
            self.candidate = nil
        }
        guard let current = attempt else { return }
        current.handsFree = handsFree
        guard let audio = current.audio else {
            fail(
                current.captureError
                    ?? SourcedFailure("Microphone", DictationError("Microphone unavailable.")))
            return
        }
        current.present(on: panel)
        current.presentWhenSoundArrives(on: panel) { [weak self] in self?.attempt === $0 }
        if let run = current.run {
            if current.usesLive { run.enableLive() }
            return
        }
        let id = current.id
        let run = TranscriptionRun(
            trace: current.trace,
            onRecordingLimit: { [weak self] in
                guard let self, self.attempt?.id == id else { return }
                self.finish()
                self.keyboard.reset()
            },
            onUnrecognized: { [weak self, weak current] file, duration, error in
                guard let self, let current,
                    self.attempt === current || self.finishingInHistory[id] === current
                else { return }
                saveHistory(current, duration: duration, outcome: .unrecognized(file, error))
            },
            update: { [weak self, weak current] update in
                guard let self, let current else { return }
                self.handle(update, for: current)
            })
        current.transcribe(audio, with: run)
    }

    private func handle(_ update: TranscriptionRun.Update, for current: DictationAttempt) {
        let foreground = attempt === current
        guard foreground || finishingInHistory[current.id] === current else { return }
        switch update {
        case .preview(let text):
            if foreground { preview(text) }
            return
        case .final(let text):
            if !text.allSatisfy(\.isWhitespace), let run = current.run {
                saveHistory(current, duration: run.duration, outcome: .transcript(text))
            }
            if foreground { complete(text) }
        case .failure(let error):
            if foreground {
                fail(error)
            } else {
                errors.record(source: current.provider.name, error: error, session: current.id)
            }
        }
        finishingInHistory.removeValue(forKey: current.id)
    }

    private func finish() {
        guard let current = attempt, !current.stopping else { return }
        current.stopping = true
        current.run?.expectFinal()
        current.microphone.stop()
        current.trace.record("audio.stopped")
        current.present(on: panel)
    }

    private func preview(_ text: String) {
        guard let attempt else { return }
        if !attempt.hasShownWords && !text.allSatisfy(\.isWhitespace) {
            attempt.hasShownWords = true
            attempt.trace.record("provider.firstPreview")
        }
        attempt.preview = text
        attempt.present(on: panel)
    }

    private func complete(_ text: String) {
        guard let current = attempt else { return }
        current.delivery = Task { [weak self, weak current] in
            guard let self, let current, attempt === current else { return }
            if !text.allSatisfy(\.isWhitespace) {
                let submitted = await current.insertion?.paste(text) == true
                guard attempt === current else { return }
                if !submitted {
                    errors.record(
                        source: "Text insertion",
                        message: "Could not send Paste to the original window.", session: current.id
                    )
                }
                current.trace.record(
                    submitted ? "delivery.pasteSent" : "delivery.notSent", level: .info)
            }
            attempt = nil
            panel.hide()
            current.trace.record("panel.hidden")
            prepareWhenIdle()
        }
    }

    private func fail(_ error: Error) {
        defer { prepareWhenIdle() }
        let current = attempt
        current?.trace.record("attempt.failed code=\((error as NSError).code)")
        attempt = nil
        current?.cancel()
        if candidate == nil { keyboard.reset() }
        errors.record(
            source: current?.provider.name ?? "Dictation", error: error, session: current?.id)
        panel.handleFailure(error)
    }

    private func cancelActive() {
        guard let current = attempt else { return }
        attempt = nil
        current.trace.record("attempt.cancelled")
        current.cancel()
        if current.run != nil { panel.hide() }
    }
}

extension DictationController {
    func shutdown() {
        inputAvailable = false
        providerSelection = nil
        preparation?.cancel()
        keys = nil
        pendingProvider = nil
        candidate?.microphone.stop()
        candidate = nil
        cancelActive()
        for current in finishingInHistory.values { current.cancel() }
        finishingInHistory.removeAll()
        keyboard.stop()
    }

    @discardableResult
    func refreshKeyboard() -> ActivationMonitor.Mode {
        guard inputAvailable,
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        else {
            return .unavailable
        }
        if configurationChanges == nil {
            configurationChanges = settings.$binding.combineLatest(settings.$recordingBinding)
                .dropFirst().sink { [weak self] _ in self?.keyboard.reset() }
        }
        return keyboard.install()
    }

    func startInput(keys: ProviderKey, preparedProvider: String? = nil) {
        guard self.keys == nil else { return }
        self.keys = keys
        for provider in providers where provider.id != settings.providerID {
            let id = provider.id
            Task {
                await provider.resumePendingCleanup {
                    try await keys.revalidate(for: id).get()
                    return try keys.read(for: id)
                }
            }
        }
        var prepared = preparedProvider
        providerSelection = settings.$providerID.removeDuplicates().sink { [weak self] provider in
            guard let self else { return }
            if prepared == provider {
                prepared = nil
                enableInput(for: provider)
            } else {
                prepared = nil
                checkProvider(provider)
            }
        }
    }

    private func checkProvider(_ provider: String) {
        guard keys != nil else { return }
        pendingProvider = provider
        prepareWhenIdle()
    }

    private func prepareWhenIdle() {
        guard keyOperations == 0, candidate == nil, attempt == nil,
            let provider = pendingProvider, let keys
        else { return }
        pendingProvider = nil
        beginKeyAccess()
        preparation = Task { [weak self] in
            let result = await keys.revalidate(for: provider)
            if !Task.isCancelled, self?.settings.providerID == provider,
                case .failure(let error) = result
            {
                self?.keyAccessFailed?(error)
            }
            self?.endKeyAccess()
        }
    }

    func saveKey(_ key: String, for provider: String) async throws {
        guard let keys else { throw CancellationError() }
        beginKeyAccess()
        defer { endKeyAccess() }
        do {
            try await keys.save(key, for: provider)
        } catch {
            errors.record(source: "Keychain", error: error)
            throw error
        }
    }

    private func beginKeyAccess() {
        keyOperations += 1
        if keyOperations == 1 {
            inputAvailable = false
            keyboard.stop()
            if candidate != nil || attempt != nil { handle(.dismiss) }
            trace.record("keychain.begin")
        }
    }

    private func endKeyAccess() {
        keyOperations -= 1
        guard keyOperations == 0 else { return }
        trace.record("keychain.end")
        guard keys != nil else { return }
        if pendingProvider != nil {
            prepareWhenIdle()
        } else {
            enableInput(for: settings.providerID)
        }
    }

    private func enableInput(for id: String) {
        if let provider = providers.first(where: { $0.id == id }),
            let key = try? keys?.read(for: id), !key.isEmpty
        {
            Task { await provider.resumePendingCleanup { key } }
        }
        inputAvailable = true
        frontmostAppChanged()
    }

    func frontmostAppChanged() {
        guard inputAvailable,
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        else { return }
        _ = permitsCapture()
        if keyboard.mode != .active { refreshKeyboard() }
    }
}
