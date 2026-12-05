import AVFoundation
import Testing
import os

@testable import FireVoice

@MainActor
struct OnboardingTests {
    @Test func firstRunRequiresExplicitKeychainActionAndRecoversAfterRevocation() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        var permissions = PermissionStatus(microphone: .notDetermined, accessibility: false)
        let backend = TestKeychain()
        let settings = VoiceSettings(defaults: defaults)
        let controller = DictationController(settings: settings)
        let flow = OnboardingFlow(
            controller: controller, defaults: defaults, keys: backend.makeStore()
        ) { permissions }
        flow.refresh()
        #expect(flow.step == .welcome)
        flow.begin()
        #expect(flow.step == .microphone)
        permissions.microphone = .denied
        flow.refresh()
        #expect(flow.step == .microphone)
        permissions.microphone = .authorized
        flow.refresh()
        #expect(flow.step == .accessibility)
        permissions.accessibility = true
        flow.refresh()
        #expect(flow.step == .keychain)
        flow.refresh()
        #expect(backend.state.withLock { $0.reads.isEmpty })
        backend.state.withLock { $0.denyReads = true }
        await flow.accessKeychain()
        #expect(flow.step == .keychain)
        #expect(flow.message != nil)
        backend.state.withLock { $0.denyReads = false }
        await flow.accessKeychain()
        #expect(flow.step == nil)
        await wait { controller.inputAvailable }
        #expect(backend.state.withLock { $0.reads } == [settings.providerID: 2])
        backend.state.withLock { $0.denyReads = true }
        flow.refresh()
        await wait { flow.step == .keychain }
        #expect(!controller.inputAvailable)
        let count = backend.state.withLock { $0.reads }
        flow.refresh()
        #expect(backend.state.withLock { $0.reads } == count)
        controller.shutdown()
    }

    @Test func restartAndProviderChangeOnlyProbeSilentlyAndDropStaleKeys() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        settings.providerID = "soniox"
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let keys = ProviderKey(
            readItem: { id in
                calls.withLock { $0.append("button " + id) }
                return ""
            },
            writeItem: { _, _ in },
            silentRead: { id in
                calls.withLock { $0.append("silent " + id) }
                guard id != "openai" else {
                    throw NSError(
                        domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
                }
                return ""
            })
        let allowed = PermissionStatus(microphone: .authorized, accessibility: true)
        let first = OnboardingFlow(
            controller: DictationController(settings: settings), defaults: defaults, keys: keys
        ) { allowed }
        first.begin()
        #expect(first.step == .keychain)
        // Simulate closing the app before the first keychain button press.
        let resumed = OnboardingFlow(
            controller: DictationController(settings: settings), defaults: defaults, keys: keys
        ) { allowed }
        resumed.refresh()
        #expect(resumed.step == .keychain)
        #expect(calls.withLock { $0.isEmpty })
        await resumed.accessKeychain()
        #expect(resumed.step == nil)
        let controller = DictationController(settings: VoiceSettings(defaults: defaults))
        let next = OnboardingFlow(controller: controller, defaults: defaults, keys: keys) {
            allowed
        }
        next.refresh()
        await wait { controller.inputAvailable }
        #expect(next.step == nil)
        try await keys.save("old", for: "openai")
        controller.settings.providerID = "openai"
        await wait { next.step == .keychain }
        await #expect(throws: NSError.self) { try await keys.read(for: "openai") }
        #expect(calls.withLock { $0 } == ["button soniox", "silent soniox", "silent openai"])
        await next.accessKeychain()
        #expect(next.step == nil)
        #expect(calls.withLock { $0.last } == "button openai")
        controller.shutdown()
    }

    @Test func duplicateClicksAndStaleProviderResponseCannotFinishSetup() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let settings = VoiceSettings(defaults: defaults)
        let controller = DictationController(settings: settings)
        settings.providerID = "soniox"
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let release = DispatchSemaphore(value: 0)
        let keys = ProviderKey(
            readItem: { id in
                reads.withLock { $0.append(id) }
                if id == "soniox" { _ = release.wait(timeout: .now() + 3) }
                return "fixture"
            }, writeItem: { _, _ in },
            silentRead: { _ in
                Issue.record("Unexpected automatic read during first run")
                return ""
            })
        let flow = OnboardingFlow(controller: controller, defaults: defaults, keys: keys) {
            PermissionStatus(microphone: .authorized, accessibility: true)
        }
        flow.begin()
        let attempt = Task { await flow.accessKeychain() }
        await wait { reads.withLock { !$0.isEmpty } }
        flow.refresh()
        await flow.accessKeychain()
        settings.providerID = "openai"
        release.signal()
        await attempt.value
        #expect(flow.step == .keychain)
        #expect(!controller.inputAvailable)
        #expect(reads.withLock { $0 } == ["soniox"])
        await flow.accessKeychain()
        #expect(flow.step == nil)
        #expect(reads.withLock { $0 } == ["soniox", "openai"])
        controller.shutdown()
    }
}
