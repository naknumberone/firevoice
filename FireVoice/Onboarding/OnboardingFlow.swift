import AVFoundation
import Combine
import Security

enum OnboardingStep: String, CaseIterable {
    case welcome, microphone, accessibility, keychain
}

struct OnboardingPageState: Equatable {
    let step: OnboardingStep?
    var confirmed = false
}

@MainActor
final class OnboardingFlow: ObservableObject {
    @Published private(set) var step: OnboardingStep?
    @Published private(set) var page: OnboardingPageState
    private var confirmation: Task<Void, Never>?
    @Published private(set) var permissions: PermissionStatus
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var checkingLaunch = false
    private(set) var opensDictation = false

    private enum Progress: Int { case new, started, completed }
    private let progressKey = "firstLaunchOnboarding.v1"
    private let controller: DictationController
    private let defaults: UserDefaults
    private let clock: DictationClock
    private let keys: ProviderKey
    private let status: () -> PermissionStatus
    private(set) var promptingForKey = false
    private var foregroundCheck: Task<Void, Never>?
    private var checkAgain = false
    private var running = false
    private var needsKeyAction: Bool

    init(
        controller: DictationController, defaults: UserDefaults = .standard,
        keys: ProviderKey = .shared, clock: DictationClock = .continuous,
        status: @escaping () -> PermissionStatus = PermissionStatus.current
    ) {
        self.controller = controller
        self.defaults = defaults
        self.keys = keys
        self.clock = clock
        self.status = status
        permissions = status()
        let progress = Progress(rawValue: defaults.integer(forKey: progressKey)) ?? .new
        needsKeyAction = progress != .completed
        let initial: OnboardingStep? = progress == .new ? .welcome : nil
        step = initial
        page = OnboardingPageState(step: initial)
        checkingLaunch = progress != .new
        controller.keyAccessFailed = { [weak self] error in self?.requireKeyAction(error) }
    }

    func begin() {
        guard step == .welcome else { return }
        defaults.set(Progress.started.rawValue, forKey: progressKey)
        permissions = status()
        move(to: missingPermission ?? .keychain)
    }

    func refresh() { refresh(probeKey: true) }

    func refresh(probeKey: Bool) {
        permissions = status()
        guard step != .welcome, !busy else { return }
        if let missing = missingPermission {
            stopInput()
            checkingLaunch = false
            move(to: missing)
        } else if needsKeyAction {
            checkingLaunch = false
            move(to: .keychain)
        } else if running {
            if probeKey { verifyCurrentKey() }
        } else {
            // Validate the persisted route against the actual item before enabling dictation.
            busy = true
            Task { await loadKey(interactively: false) }
        }
    }

    private func verifyCurrentKey() {
        guard foregroundCheck == nil else {
            checkAgain = true
            return
        }
        foregroundCheck = Task {
            repeat {
                checkAgain = false
                let provider = controller.settings.providerID
                let result = await keys.revalidate(for: provider)
                guard !Task.isCancelled else { return }
                if running, provider == controller.settings.providerID,
                    case .failure(let error) = result
                {
                    requireKeyAction(error)
                    return
                }
            } while checkAgain
            foregroundCheck = nil
        }
    }

    private var missingPermission: OnboardingStep? {
        if permissions.microphone != .authorized { return .microphone }
        return permissions.accessibility ? nil : .accessibility
    }

    func requestMicrophone() async {
        guard step == .microphone, !busy else { return }
        busy = true
        await permissions.requestMicrophone()
        busy = false
        refresh()
    }

    func accessKeychain() async {
        guard step == .keychain, !busy else { return }
        busy = true
        message = nil
        promptingForKey = true
        defer { promptingForKey = false }
        await loadKey(interactively: true)
    }

    private func loadKey(interactively: Bool) async {
        do {
            try await controller.settings.resolveTranscriptionDefaults(using: keys)
        } catch {
            guard interactively else {
                busy = false
                permissions = status()
                requireKeyAction(error)
                return
            }
            // The button still authorizes the current provider. Leave missing preferences
            // unresolved so a later launch can retry without switching accounts mid-session.
            // Metadata lookup always runs without prompting, including on a button click.
            if !ProviderKey.needsConsent(error) {
                controller.errors.record(source: "Keychain", error: error)
            }
        }
        permissions = status()
        if let missing = missingPermission {
            busy = false
            checkingLaunch = false
            move(to: missing)
            return
        }
        let provider = controller.settings.providerID
        let result = await keys.prepare(for: provider, allowInteraction: interactively)
        busy = false
        permissions = status()
        guard provider == controller.settings.providerID else {
            refresh()
            return
        }
        if case .failure(let error) = result { requireKeyAction(error, interactive: interactively) }
        if let missing = missingPermission {
            move(to: missing)
            checkingLaunch = false
            return
        }
        guard case .success = result else { return }
        opensDictation = step != nil
        needsKeyAction = false
        defaults.set(Progress.completed.rawValue, forKey: progressKey)
        message = nil
        running = true
        controller.startInput(keys: keys, preparedProvider: provider)
        move(to: nil)
        checkingLaunch = false
    }

    private func requireKeyAction(_ error: Error, interactive: Bool = false) {
        stopInput()
        needsKeyAction = true
        checkingLaunch = false
        let error = error as NSError
        let needsConsent = ProviderKey.needsConsent(error)
        if !interactive && needsConsent {
            message = nil
        } else {
            controller.errors.record(source: "Keychain", error: error)
            let canceled =
                error.domain == NSOSStatusErrorDomain && error.code == Int(errSecUserCanceled)
            if needsConsent || canceled {
                message = "Access wasn’t granted. You can try again when you’re ready."
            } else {
                message = "The keychain could not be read. " + error.localizedDescription
            }
        }
        move(to: missingPermission ?? .keychain)
    }

    private func move(to next: OnboardingStep?) {
        guard step != next else { return }
        let previous = step
        step = next
        confirmation?.cancel()
        let showSuccess: Bool
        switch previous {
        case .microphone: showSuccess = permissions.microphone == .authorized
        case .accessibility: showSuccess = permissions.accessibility && next != .microphone
        case .keychain: showSuccess = next == nil
        default: showSuccess = false
        }
        guard showSuccess, page.step == previous else {
            page = OnboardingPageState(step: next)
            return
        }
        page = OnboardingPageState(step: previous, confirmed: true)
        confirmation = Task { [weak self, clock] in
            try? await clock.sleep(for: .milliseconds(520))
            guard !Task.isCancelled else { return }
            self?.page = OnboardingPageState(step: next)
        }
    }

    private func stopInput() {
        guard running else { return }
        foregroundCheck?.cancel()
        foregroundCheck = nil
        running = false
        controller.shutdown()
    }
}
