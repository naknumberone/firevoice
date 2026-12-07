import AppKit
import Carbon.HIToolbox
import Combine

@MainActor
final class DictationController {
    @MainActor private final class Attempt {
        let id = UUID()
        let provider: any TranscriptionProvider
        let livePolicy: LivePolicy
        let options: TranscriptionOptions
        let microphone: any MicrophoneInput
        var audio: AsyncThrowingStream<Data, Error>?
        var captureError: Error?
        var run: TranscriptionRun?
        var delivery: Task<Void, Never>?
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
            return stopping ? .processing : .recording(microphone.meter)
        }

        init(
            provider: any TranscriptionProvider, livePolicy: LivePolicy, terms: [String],
            input: any MicrophoneInput,
            trace: DictationTrace
        ) {
            self.trace = DictationTrace(log: trace.log, session: id)
            self.microphone = input
            self.provider = provider
            self.livePolicy = livePolicy
            options = TranscriptionOptions(languages: ["ru", "en"], terms: terms)
        }
    }

    let settings: VoiceSettings
    let providers: [any TranscriptionProvider]
    let panel: any DictationPresenting
    private let makeMicrophone: () -> any MicrophoneInput
    let trace: DictationTrace
    private let secureInput: () -> Bool
    private let captureInsertion: (DictationTrace) -> TextInsertion?
    private var candidate: Attempt?
    private var attempt: Attempt?
    private(set) var recoverableText = ""
    lazy var keyboard = ActivationMonitor(
        settings: settings, trace: trace, secureInput: secureInput,
        canDismiss: { [weak self] in self?.attempt != nil || self?.panel.isVisible == true },
        onAction: { [weak self] in self?.handle($0) })

    private var configurationChanges: AnyCancellable?
    private var providerSelection: AnyCancellable?
    private var keys: ProviderKey?
    private var pendingProvider: String?
    private var keyOperations = 0
    var keyAccessFailed: ((Error) -> Void)?
    private var preparation: Task<Void, Never>?
    private(set) var inputAvailable = false

    init(
        settings: VoiceSettings = VoiceSettings(),
        providers: [any TranscriptionProvider] = [SonioxProvider(), OpenAIProvider()],
        panel: any DictationPresenting = DictationPanel(),
        microphone: @escaping () -> any MicrophoneInput = { MicrophoneCapture() },
        secureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        trace: DictationTrace = .standard,
        insertion: @escaping (DictationTrace) -> TextInsertion? = { trace in
            guard let field = AccessibilityDestination(trace: trace) else { return nil }
            return TextInsertion(destination: field, trace: trace)
        }
    ) {
        self.trace = trace
        self.settings = settings
        self.providers = providers
        self.panel = panel
        self.secureInput = secureInput
        makeMicrophone = microphone
        captureInsertion = insertion
    }

    func handle(_ action: ActivationGesture.Action) {
        defer { prepareWhenIdle() }
        if action != .arm {
            (candidate?.trace ?? attempt?.trace ?? trace).record(
                "gesture." + String(describing: action))
        }
        switch action {
        case .arm: arm()
        case .hold: activate(handsFree: false)
        case .handsFree: activate(handsFree: true)
        case .finish: finish()
        case .dismiss:
            candidate?.microphone.stop()
            candidate = nil
            cancelActive()
            panel.hide()
        case .cancel:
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
        guard let provider = providers.first(where: { $0.id == settings.providerID }) else {
            return
        }
        let current = Attempt(
            provider: provider, livePolicy: settings.livePolicy, terms: settings.terms,
            input: makeMicrophone(), trace: trace)
        current.trace.record("attempt.armed provider=" + provider.id)
        candidate = current
        current.insertion = captureInsertion(current.trace)
        guard permitsCapture() else { return }
        guard current.insertion != nil else {
            current.trace.record("target.unavailable")
            current.captureError = DictationError("Could not access the focused text field.")
            return
        }
        current.trace.record("target.captured")
        do {
            current.audio = try current.microphone.start(sampleRate: provider.sampleRate)
            current.trace.record("audio.started")
        } catch {
            current.trace.record("audio.startFailed code=\((error as NSError).code)")
            current.captureError = error
        }
    }

    private func activate(handsFree: Bool) {
        guard permitsCapture() else { return }
        if let candidate {
            cancelActive()
            attempt = candidate
            self.candidate = nil
        }
        guard let current = attempt else { return }
        current.handsFree = handsFree
        guard let audio = current.audio else {
            fail(current.captureError ?? DictationError("Microphone unavailable."))
            return
        }
        present(current)
        if let run = current.run {
            if current.usesLive { run.enableLive() }
            return
        }
        let id = current.id
        let run = TranscriptionRun(trace: current.trace) { [weak self] update in
            guard let self, self.attempt?.id == id else { return }
            switch update {
            case .preview(let text): preview(text)
            case .final(let text): complete(text)
            case .failure(let error): fail(error)
            }
        }
        current.run = run
        let provider = current.provider
        let options = current.options
        let input: TranscriptionRun.Input =
            current.usesLive
            ? .live
            : .recorded(sampleRate: provider.sampleRate) { file in
                try await provider.transcribe(file: file, options: options)
            }
        run.start(audio: audio, input: input) { try await provider.start(options: options) }
    }

    private func finish() {
        guard let current = attempt, !current.stopping else { return }
        current.stopping = true
        current.run?.expectFinal()
        current.microphone.stop()
        current.trace.record("audio.stopped")
        present(current)
    }

    private func present(_ current: Attempt) {
        if let content = current.presentation {
            panel.show(content)
        } else {
            panel.hide()
        }
    }

    private func preview(_ text: String) {
        guard let attempt else { return }
        if !attempt.hasShownWords && !text.allSatisfy(\.isWhitespace) {
            attempt.hasShownWords = true
            attempt.trace.record("provider.firstPreview")
        }
        attempt.preview = text
        present(attempt)
        if attempt.handsFree { attempt.insertion?.preview(text) }
    }

    private func complete(_ text: String) {
        guard let current = attempt else { return }
        recoverableText = text
        current.delivery = Task { [weak self, weak current] in
            guard let self, let current, attempt === current else { return }
            let inserted = await current.insertion?.finish(text) == true
            guard attempt === current else { return }
            attempt = nil
            current.trace.record(inserted ? "delivery.inserted" : "delivery.notInserted")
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
        current?.microphone.stop()
        current?.run?.cancel()
        if candidate == nil { keyboard.reset() }
        if let draft = current?.preview, !draft.isEmpty {
            recoverableText = draft
        }
        panel.show(.error(accessibilityLabel: error.localizedDescription))
    }

    func shutdown() {
        inputAvailable = false
        providerSelection = nil
        preparation?.cancel()
        keys = nil
        pendingProvider = nil
        candidate?.microphone.stop()
        candidate = nil
        cancelActive()
        keyboard.stop()
    }

    private func cancelActive() {
        guard let current = attempt else { return }
        attempt = nil
        current.trace.record("attempt.cancelled")
        if current.delivery == nil, !current.preview.isEmpty { recoverableText = current.preview }
        current.microphone.stop()
        current.run?.cancel()
        current.delivery?.cancel()
        if current.run != nil { panel.hide() }
    }
}

extension DictationController {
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
        var prepared = preparedProvider
        providerSelection = settings.$providerID.removeDuplicates().sink { [weak self] provider in
            guard let self else { return }
            if prepared == provider {
                prepared = nil
                inputAvailable = true
                frontmostAppChanged()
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
            let result = await keys.prepare(for: provider)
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
        try await keys.save(key, for: provider)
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
            inputAvailable = true
            frontmostAppChanged()
        }
    }

    func frontmostAppChanged() {
        guard inputAvailable,
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        else { return }
        if permitsCapture() {
            AccessibilityDestination.prepare(NSWorkspace.shared.frontmostApplication)
        }
        if keyboard.mode != .active { refreshKeyboard() }
    }
}
