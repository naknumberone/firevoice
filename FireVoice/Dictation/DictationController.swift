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
        var handsFree = false
        var stopping = false
        init(provider: any TranscriptionProvider, terms: [String], input: any MicrophoneInput) {
            self.microphone = input
            self.provider = provider
            options = TranscriptionOptions(languages: ["ru", "en"], terms: terms)
        }
    }

    let settings: VoiceSettings
    let providers: [any TranscriptionProvider]
    let panel: any DictationPresenting
    private let makeMicrophone: () -> any MicrophoneInput
    private let captureInsertion: () -> TextInsertion?
    private var candidate: Attempt?
    private var attempt: Attempt?
    private(set) var recoverableText = ""
    lazy var keyboard = ActivationMonitor(settings: settings) { [weak self] in self?.handle($0) }

    private var configurationChanges: AnyCancellable?

    init(
        settings: VoiceSettings = VoiceSettings(),
        providers: [any TranscriptionProvider] = [SonioxProvider(), OpenAIProvider()],
        panel: any DictationPresenting = DictationPanel(),
        microphone: @escaping () -> any MicrophoneInput = { MicrophoneCapture() },
        insertion: @escaping () -> TextInsertion? = {
            guard let field = AccessibilityDestination() else { return nil }
            return TextInsertion(destination: field)
        }
    ) {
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
        switch action {
        case .arm: arm()
        case .hold: activate(handsFree: false)
        case .handsFree: activate(handsFree: true)
        case .finish: finish()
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
            provider: provider, terms: settings.terms, input: makeMicrophone())
        candidate = current
        current.insertion = captureInsertion()
        let id = current.id
        do {
            let meter: @Sendable (Double) -> Void = { [weak self] value in
                Task { @MainActor in
                    guard let self, self.attempt?.id == id else { return }
                    self.panel.display.level = value
                }
            }
            current.audio = try current.microphone.start(
                sampleRate: provider.sampleRate, level: meter)
        } catch { current.captureError = error }
    }

    private func activate(handsFree: Bool) {
        if let candidate {
            cancelActive()
            attempt = candidate
            self.candidate = nil
        }
        guard let current = attempt else { return }
        current.handsFree = handsFree
        let display = panel.display
        display.status = handsFree ? "Hands-free" : "Listening"
        display.finished = false
        if current.run == nil { display.text = "" }
        panel.show()
        guard let audio = current.audio else {
            fail(current.captureError ?? DictationError("Microphone unavailable."))
            return
        }
        guard current.run == nil else { return }
        let id = current.id
        let run = StreamRun { [weak self] update in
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
        panel.display.status = "Finishing…"
    }

    private func preview(_ text: String) {
        panel.display.text = text
        if let attempt, attempt.handsFree { _ = attempt.insertion?.preview(text) }
    }

    private func complete(_ text: String) {
        guard let current = attempt else { return }
        current.delivery = Task { [weak self, weak current] in
            guard let self, let current, attempt === current else { return }
            let inserted = await current.insertion?.finish(text) == true
            guard attempt === current else { return }
            attempt = nil
            panel.display.text = text
            panel.display.status = "Transcript"
            panel.display.finished = true
            recoverableText = text
            if text.isEmpty || inserted { panel.hide() }
        }
    }

    private func fail(_ error: Error) {
        let current = attempt
        attempt = nil
        current?.microphone.stop()
        current?.run?.cancel()
        if candidate == nil { keyboard.reset() }
        panel.display.status = error.localizedDescription
        panel.display.finished = true
        if !panel.display.text.isEmpty { recoverableText = panel.display.text }
        panel.show()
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
        if current.run != nil, !panel.display.text.isEmpty { recoverableText = panel.display.text }
        current.microphone.stop()
        current.run?.cancel()
        current.delivery?.cancel()
        if current.run != nil { panel.hide() }
    }
}
