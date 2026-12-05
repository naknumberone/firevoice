import AppKit
import Combine

@MainActor
final class DictationController {
    @MainActor private final class Attempt {
        let id = UUID()
        let provider: any TranscriptionProvider
        let options: TranscriptionOptions
        let microphone = MicrophoneCapture()
        var audio: AsyncThrowingStream<Data, Error>?
        var captureError: Error?
        var run: StreamRun?
        let insertion = AccessibilityDestination().flatMap { TextInsertion(destination: $0) }
        var handsFree = false
        var stopping = false
        init(provider: any TranscriptionProvider, terms: [String]) {
            self.provider = provider
            options = TranscriptionOptions(languages: ["ru", "en"], terms: terms)
        }
    }

    let settings = VoiceSettings()
    let providers: [any TranscriptionProvider] = [SonioxProvider()]
    let panel = DictationPanel()
    private var attempt: Attempt?
    private(set) var recoverableText = ""
    lazy var keyboard = ActivationMonitor(settings: settings) { [weak self] in self?.handle($0) }

    private var configurationChanges: AnyCancellable?

    func refreshKeyboard() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else {
            return
        }
        if configurationChanges == nil {
            configurationChanges = settings.$binding.combineLatest(settings.$recordingBinding)
                .dropFirst().sink { [weak self] _ in self?.keyboard.reset() }
        }
        if AXIsProcessTrusted() || CGPreflightListenEventAccess() { keyboard.install() }
    }

    func handle(_ action: ActivationGesture.Action) {
        switch action {
        case .arm: arm()
        case .hold: activate(handsFree: false)
        case .handsFree: activate(handsFree: true)
        case .finish: finish()
        case .cancel: cancel()
        }
    }

    private func arm() {
        cancel()
        guard let provider = providers.first(where: { $0.id == settings.providerID }) else {
            return
        }
        let current = Attempt(provider: provider, terms: settings.terms)
        attempt = current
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
        if let attempt, attempt.handsFree { _ = attempt.insertion?.apply(text, final: false) }
    }

    private func complete(_ text: String) {
        let inserted = attempt?.insertion?.apply(text, final: true) == true
        attempt = nil
        panel.display.text = text
        panel.display.status = "Transcript"
        panel.display.finished = true
        recoverableText = text
        if text.isEmpty || inserted { panel.hide() }
    }

    private func fail(_ error: Error) {
        let current = attempt
        attempt = nil
        current?.microphone.stop()
        current?.run?.cancel()
        keyboard.reset()
        panel.display.status = error.localizedDescription
        panel.display.finished = true
        if !panel.display.text.isEmpty { recoverableText = panel.display.text }
        panel.show()
    }

    func cancel() {
        guard let current = attempt else { return }
        attempt = nil
        if current.run != nil, !panel.display.text.isEmpty { recoverableText = panel.display.text }
        current.microphone.stop()
        current.run?.cancel()
        if current.run != nil { panel.hide() }
    }
}
