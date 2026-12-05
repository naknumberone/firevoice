import AVFoundation
import Combine
import Security

enum OnboardingStep: String, CaseIterable {
    case welcome, microphone, accessibility, keychain
}

@MainActor
final class OnboardingFlow: ObservableObject {
    @Published private(set) var step: OnboardingStep?
    @Published private(set) var permissions: PermissionStatus
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var checkingLaunch = false
    private(set) var opensDictation = false

    private enum Progress: Int { case new, started, completed }
    private let progressKey = "firstLaunchOnboarding.v1"
    private let controller: DictationController
    private let defaults: UserDefaults
    private let keys: ProviderKey
    private let status: () -> PermissionStatus
    private(set) var promptingForKey = false
    private var foregroundCheck: Task<Void, Never>?
    private var running = false
    private var needsKeyAction: Bool

    init(
        controller: DictationController, defaults: UserDefaults = .standard,
        keys: ProviderKey = .shared,
        status: @escaping () -> PermissionStatus = PermissionStatus.current
    ) {
        self.controller = controller
        self.defaults = defaults
        self.keys = keys
        self.status = status
        permissions = status()
        let progress = Progress(rawValue: defaults.integer(forKey: progressKey)) ?? .new
        needsKeyAction = progress != .completed
        step = progress == .new ? .welcome : nil
        checkingLaunch = progress != .new
        controller.keyAccessFailed = { [weak self] error in self?.requireKeyAction(error) }
    }

    var providerName: String {
        controller.providers.first { $0.id == controller.settings.providerID }?.name
            ?? controller.settings.providerID
    }

    func begin() {
        guard step == .welcome else { return }
        defaults.set(Progress.started.rawValue, forKey: progressKey)
        step = .microphone
        refresh()
    }

    func refresh() { refresh(probeKey: true) }

    func refresh(probeKey: Bool) {
        permissions = status()
        guard step != .welcome, !busy else { return }
        if let missing = missingPermission {
            stopInput()
            checkingLaunch = false
            step = missing
        } else if needsKeyAction {
            checkingLaunch = false
            step = .keychain
        } else if running {
            if probeKey { verifyCurrentKey() }
        } else {
            // Validate the persisted route against the actual item before enabling dictation.
            busy = true
            Task { await loadKey(interactively: false) }
        }
    }

    private func verifyCurrentKey() {
        guard foregroundCheck == nil else { return }
        let provider = controller.settings.providerID
        foregroundCheck = Task {
            let result = await keys.prepare(for: provider)
            guard !Task.isCancelled else { return }
            foregroundCheck = nil
            if running, provider == controller.settings.providerID,
                case .failure(let error) = result
            {
                requireKeyAction(error)
            }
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
            step = missing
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
        step = nil
        checkingLaunch = false
    }

    private func requireKeyAction(_ error: Error, interactive: Bool = false) {
        stopInput()
        needsKeyAction = true
        checkingLaunch = false
        let error = error as NSError
        switch (error.domain, OSStatus(truncatingIfNeeded: error.code)) {
        case (NSOSStatusErrorDomain, errSecInteractionNotAllowed),
            (NSOSStatusErrorDomain, errSecInteractionRequired),
            (NSOSStatusErrorDomain, errSecAuthFailed) where !interactive:
            message = nil
        case (NSOSStatusErrorDomain, errSecUserCanceled), (NSOSStatusErrorDomain, errSecAuthFailed):
            message = "Access wasn’t granted. You can try again when you’re ready."
        default:
            message = "The keychain could not be read. " + error.localizedDescription
        }
        step = missingPermission ?? .keychain
    }

    private func stopInput() {
        guard running else { return }
        foregroundCheck?.cancel()
        foregroundCheck = nil
        running = false
        controller.shutdown()
    }
}
