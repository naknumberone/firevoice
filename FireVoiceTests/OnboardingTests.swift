import AVFoundation
import Testing
import os

@testable import FireVoice

@MainActor
struct OnboardingTests {
    @Test func firstRunWaitsForPermissionsBeforeOfferingKeychainAccess() throws {
        let setup = try Setup()
        setup.permissions = PermissionStatus(microphone: .notDetermined, accessibility: false)
        let flow = setup.makeFlow()
        flow.refresh()
        #expect(flow.step == .welcome)
        flow.begin()
        #expect(flow.step == .microphone)
        setup.permissions.microphone = .denied
        flow.refresh()
        #expect(flow.step == .microphone)
        setup.permissions.microphone = .authorized
        flow.refresh()
        #expect(flow.step == .accessibility)
        setup.permissions.accessibility = true
        flow.refresh()
        #expect(flow.step == .keychain)
        #expect(setup.backend.state.withLock { $0.reads.isEmpty })
    }

    @Test func retryAfterDeniedKeyAccessEnablesInput() async throws {
        let setup = try Setup()
        let flow = setup.makeFlow()
        defer { setup.controller.shutdown() }
        flow.begin()
        setup.backend.state.withLock { $0.denyReads = true }
        await flow.accessKeychain()
        try #require(flow.step == .keychain && flow.message != nil)
        #expect(setup.controller.errors.entries.map(\.source) == ["Keychain"])
        setup.backend.state.withLock { $0.denyReads = false }
        await flow.accessKeychain()
        try await waitFor { setup.controller.inputAvailable }
        #expect(flow.step == nil)
        #expect(
            setup.backend.state.withLock { $0.reads } == [setup.controller.settings.providerID: 2])
    }

    @Test func revokedAccessDisablesInputAndWaitsForExplicitConsent() async throws {
        let setup = try Setup()
        let flow = setup.makeFlow()
        defer { setup.controller.shutdown() }
        flow.begin()
        await flow.accessKeychain()
        try await waitFor { setup.controller.inputAvailable }
        setup.backend.state.withLock { $0.denyReads = true }
        flow.refresh()
        try await waitFor { flow.step == .keychain }
        #expect(!setup.controller.inputAvailable)
        let reads = setup.backend.state.withLock { $0.reads }
        flow.refresh()
        #expect(setup.backend.state.withLock { $0.reads } == reads)
    }

    @Test func interruptedFirstRunRestoresKeychainStepWithoutReadingSecrets() throws {
        let setup = try Setup()
        setup.makeFlow().begin()
        let resumed = setup.makeFlow()
        resumed.refresh()
        #expect(resumed.step == .keychain)
        #expect(setup.backend.state.withLock { $0.reads.isEmpty })
    }

    @Test(arguments: [errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired])
    func restartRequestsConsentWithoutRecordingAPasswordFailure(status: OSStatus) async throws {
        let setup = try Setup()
        defer { setup.controller.shutdown() }
        setup.defaults.set(2, forKey: "firstLaunchOnboarding.v1")
        let keys = ProviderKey(
            readItem: { _ in "granted" }, writeItem: { _, _ in },
            silentRead: { _ in throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) })
        let flow = setup.makeFlow(keys: keys)
        flow.refresh()
        try await waitFor { flow.step == .keychain }
        #expect(flow.message == nil)
        await flow.accessKeychain()
        #expect(flow.step == nil && setup.controller.inputAvailable)
        #expect(setup.controller.errors.entries.isEmpty)
    }

    @Test func completedSetupSilentlyPreparesKeyOnRestart() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let setup = try Setup(defaults: defaults)
        let first = setup.makeFlow()
        first.begin()
        await first.accessKeychain()
        setup.controller.shutdown()
        let resumed = try Setup(defaults: defaults)
        defer { resumed.controller.shutdown() }
        let keys = ProviderKey(
            readItem: { _ in
                Issue.record("Restart asked for interactive access")
                return ""
            }, writeItem: { _, _ in }, silentRead: { _ in "restored" })
        let flow = resumed.makeFlow(keys: keys)
        flow.refresh()
        try await waitFor { resumed.controller.inputAvailable }
        #expect(flow.step == nil)
        #expect(try keys.read(for: resumed.controller.settings.providerID) == "restored")
    }

    @Test func providerSwitchDropsStaleKeyUntilExplicitAccess() async throws {
        let setup = try Setup()
        defer { setup.controller.shutdown() }
        setup.controller.settings.providerID = "soniox"
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let keys = ProviderKey(
            readItem: { id in
                calls.withLock { $0.append("button " + id) }
                return "granted"
            }, writeItem: { _, _ in },
            silentRead: { id in
                calls.withLock { $0.append("silent " + id) }
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
            })
        let flow = setup.makeFlow(keys: keys)
        flow.begin()
        await flow.accessKeychain()
        try await keys.save("old", for: "openai")
        setup.controller.settings.providerID = "openai"
        try await waitFor { flow.step == .keychain }
        #expect(throws: NSError.self) { try keys.read(for: "openai") }
        await flow.accessKeychain()
        #expect(flow.step == nil)
        #expect(calls.withLock { $0 } == ["button soniox", "silent openai", "button openai"])
    }

    @Test func secondKeychainClickDoesNotStartAnotherRead() async throws {
        let prompt = try PendingPrompt()
        defer { prompt.setup.controller.shutdown() }
        let attempt = try await prompt.start()
        prompt.flow.refresh()
        await prompt.flow.accessKeychain()
        prompt.release.signal()
        await attempt.value
        #expect(prompt.flow.step == nil)
        #expect(prompt.reads.withLock { $0 } == ["soniox"])
    }

    @Test func responseForPreviousProviderCannotFinishSetup() async throws {
        let prompt = try PendingPrompt()
        defer { prompt.setup.controller.shutdown() }
        let attempt = try await prompt.start()
        prompt.setup.controller.settings.providerID = "openai"
        prompt.release.signal()
        await attempt.value
        #expect(prompt.flow.step == .keychain)
        #expect(!prompt.setup.controller.inputAvailable)
        await prompt.flow.accessKeychain()
        #expect(prompt.flow.step == nil)
        #expect(prompt.reads.withLock { $0 } == ["soniox", "openai"])
    }
}

@MainActor
private final class Setup {
    let defaults: UserDefaults
    let controller: DictationController
    let backend = TestKeychain()
    var permissions = PermissionStatus(microphone: .authorized, accessibility: true)

    init(defaults: UserDefaults? = nil) throws {
        self.defaults = try #require(defaults ?? UserDefaults(suiteName: UUID().uuidString))
        controller = DictationController(settings: VoiceSettings(defaults: self.defaults))
    }

    func makeFlow(keys: ProviderKey? = nil) -> OnboardingFlow {
        OnboardingFlow(
            controller: controller, defaults: defaults, keys: keys ?? backend.makeStore()
        ) {
            self.permissions
        }
    }
}

@MainActor
private struct PendingPrompt {
    let setup: Setup
    let reads = OSAllocatedUnfairLock(initialState: [String]())
    let release = DispatchSemaphore(value: 0)
    let flow: OnboardingFlow

    init() throws {
        setup = try Setup()
        setup.controller.settings.providerID = "soniox"
        let keys = ProviderKey(
            readItem: { [reads, release] id in
                reads.withLock { $0.append(id) }
                if id == "soniox", release.wait(timeout: .now() + 10) == .timedOut {
                    throw CancellationError()
                }
                return "fixture"
            }, writeItem: { _, _ in },
            silentRead: { _ in
                Issue.record("Unexpected automatic read during first run")
                return ""
            })
        flow = setup.makeFlow(keys: keys)
    }

    func start() async throws -> Task<Void, Never> {
        flow.begin()
        let attempt = Task { await flow.accessKeychain() }
        try await waitFor { reads.withLock { !$0.isEmpty } }
        return attempt
    }
}
