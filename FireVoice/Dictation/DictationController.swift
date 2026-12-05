import AppKit
import Combine

@MainActor
final class DictationController {
    @MainActor private final class Attempt {
        let id = UUID()
        let provider: any TranscriptionProvider
        let options: TranscriptionOptions
        let microphone: any MicrophoneInput
        var audio: AsyncThrowingStream<Data, Error>?
        var captureError: Error?
        var run: StreamRun?
        var delivery: Task<Void, Never>?
        var insertion: TextInsertion?
        var preview = ""
        let trace: DictationTrace
        var receivedPreview = false
        var handsFree = false
        var stopping = false
        init(
            provider: any TranscriptionProvider, terms: [String], input: any MicrophoneInput,
            trace: DictationTrace
        ) {
            self.trace = DictationTrace(log: trace.log, session: id)
            self.microphone = input
            self.provider = provider
            options = TranscriptionOptions(languages: ["ru", "en"], terms: terms)
        }
    }

    let settings: VoiceSettings
    let providers: [any TranscriptionProvider]
    let panel: any DictationPresenting
    private let makeMicrophone: () -> any MicrophoneInput
    let trace: DictationTrace
    private let captureInsertion: (DictationTrace) -> TextInsertion?
    private var candidate: Attempt?
    private var attempt: Attempt?
    private(set) var recoverableText = ""
    lazy var keyboard = ActivationMonitor(
        settings: settings, trace: trace,
        canDismiss: { [weak self] in self?.panel.isVisible == true },
        onAction: { [weak self] in self?.handle($0) })

    private var configurationChanges: AnyCancellable?

    init(
        settings: VoiceSettings = VoiceSettings(),
        providers: [any TranscriptionProvider] = [SonioxProvider(), OpenAIProvider()],
        panel: any DictationPresenting = DictationPanel(),
        microphone: @escaping () -> any MicrophoneInput = { MicrophoneCapture() },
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
        makeMicrophone = microphone
        captureInsertion = insertion
    }

    @discardableResult
    func refreshKeyboard() -> ActivationMonitor.Mode {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return .unavailable
        }
        if configurationChanges == nil {
            configurationChanges = settings.$binding.combineLatest(settings.$recordingBinding)
                .dropFirst().sink { [weak self] _ in self?.keyboard.reset() }
        }
        return keyboard.install()
    }

    func handle(_ action: ActivationGesture.Action) {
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

    private func arm() {
        candidate?.microphone.stop()
        guard let provider = providers.first(where: { $0.id == settings.providerID }) else {
            return
        }
        let current = Attempt(
            provider: provider, terms: settings.terms, input: makeMicrophone(), trace: trace)
        current.trace.record("attempt.armed provider=" + provider.id)
        candidate = current
        current.insertion = captureInsertion(current.trace)
        current.trace.record(current.insertion == nil ? "target.unavailable" : "target.captured")
        do {
            current.audio = try current.microphone.start(sampleRate: provider.sampleRate)
            current.trace.record("audio.started")
        } catch {
            current.trace.record("audio.startFailed code=\((error as NSError).code)")
            current.captureError = error
        }
    }

    private func activate(handsFree: Bool) {
        if let candidate {
            cancelActive()
            attempt = candidate
            self.candidate = nil
        }
        guard let current = attempt else { return }
        current.handsFree = handsFree
        showPreview(current)
        guard let audio = current.audio else {
            fail(current.captureError ?? DictationError("Microphone unavailable."))
            return
        }
        guard current.run == nil else { return }
        let id = current.id
        let run = StreamRun(trace: current.trace) { [weak self] update in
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
        run.start(audio: audio) { try await provider.start(options: options) }
    }

    private func finish() {
        guard let current = attempt, !current.stopping else { return }
        current.stopping = true
        current.run?.expectFinal()
        current.microphone.stop()
        current.trace.record("audio.stopped")
        showPreview(current)
    }

    private func preview(_ text: String) {
        guard let attempt else { return }
        if !attempt.receivedPreview {
            attempt.receivedPreview = true
            attempt.trace.record("provider.firstPreview")
        }
        attempt.preview = text
        showPreview(attempt)
        if attempt.handsFree { attempt.insertion?.preview(text) }
    }

    private func showPreview(_ current: Attempt) {
        let status =
            current.stopping ? "Finishing…" : (current.handsFree ? "Hands-free" : "Listening")
        panel.show(
            current.preview.isEmpty ? status : current.preview,
            animatingWords: !current.preview.isEmpty)
    }

    private func complete(_ text: String) {
        guard let current = attempt else { return }
        recoverableText = text
        current.delivery = Task { [weak self, weak current] in
            guard let self, let current, attempt === current else { return }
            if current.insertion == nil { current.trace.record("delivery.noTarget") }
            let inserted = await current.insertion?.finish(text) == true
            guard attempt === current else { return }
            attempt = nil
            current.trace.record(inserted ? "delivery.inserted" : "delivery.notInserted")
            if text.isEmpty || inserted {
                panel.hide()
                current.trace.record("panel.hidden")
            } else {
                panel.show(text, animatingWords: true)
                current.trace.record("panel.retained")
            }
        }
    }

    private func fail(_ error: Error) {
        let current = attempt
        current?.trace.record("attempt.failed code=\((error as NSError).code)")
        attempt = nil
        current?.microphone.stop()
        current?.run?.cancel()
        if candidate == nil { keyboard.reset() }
        if let draft = current?.preview, !draft.isEmpty {
            recoverableText = draft
            panel.show(error.localizedDescription + "\n" + draft, animatingWords: false)
        } else {
            panel.show(error.localizedDescription, animatingWords: false)
        }
    }

    func shutdown() {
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
