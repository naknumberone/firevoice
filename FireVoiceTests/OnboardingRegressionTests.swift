import AVFoundation
import Combine
import Security
import Testing
import os

@testable import FireVoice

@MainActor
struct OnboardingRegressionTests {
    @Test func alreadyGrantedPermissionsDoNotPublishIntermediateSteps() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let flow = OnboardingFlow(
            controller: DictationController(settings: VoiceSettings(defaults: defaults)),
            defaults: defaults, keys: TestKeychain().makeStore()
        ) {
            PermissionStatus(microphone: .authorized, accessibility: true)
        }
        var steps: [OnboardingStep?] = []
        let token = flow.$step.removeDuplicates().sink { steps.append($0) }
        flow.begin()
        withExtendedLifetime(token) { #expect(steps == [.welcome, .keychain]) }
    }

    @Test func returningToSettingsKeepsTheKeyReadWithOneTimeConsent() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let count = OSAllocatedUnfairLock(initialState: 0)
        let stamp = KeychainRevision(id: Data([1]), modified: Date(), rules: [])
        let version = OSAllocatedUnfairLock(initialState: Optional(stamp))
        let inspections = OSAllocatedUnfairLock(initialState: 0)
        let keys = ProviderKey(
            readItem: { _ in "fixture" }, writeItem: { _, _ in },
            silentRead: { _ in
                count.withLock { $0 += 1 }
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
            },
            revision: { _ in
                inspections.withLock { $0 += 1 }
                return version.withLock { $0 }
            })
        let controller = DictationController(settings: VoiceSettings(defaults: defaults))
        let flow = OnboardingFlow(controller: controller, defaults: defaults, keys: keys) {
            PermissionStatus(microphone: .authorized, accessibility: true)
        }
        flow.begin()
        await flow.accessKeychain()
        for _ in 0..<3 {
            let previous = inspections.withLock { $0 }
            flow.refresh()
            await wait { inspections.withLock { $0 > previous } }
            await Task.yield()
        }
        #expect(count.withLock { $0 } == 1)
        #expect(try await keys.read(for: controller.settings.providerID) == "fixture")
        #expect(flow.step == nil)
        #expect(controller.inputAvailable)
        version.withLock { $0 = nil }
        flow.refresh()
        await wait { flow.step == .keychain }
        #expect(!controller.inputAvailable)
        await #expect(throws: NSError.self) {
            try await keys.read(for: controller.settings.providerID)
        }
        controller.shutdown()
    }

    @Test func eachGrantHoldsTheOutgoingPageThenAdvancesExactlyOnce() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        var status = PermissionStatus(microphone: .notDetermined, accessibility: false)
        let controller = DictationController(settings: VoiceSettings(defaults: defaults))
        let flow = OnboardingFlow(
            controller: controller, defaults: defaults, keys: TestKeychain().makeStore()
        ) { status }
        var frames: [OnboardingPageState] = []
        let token = flow.$page.sink { frames.append($0) }
        defer {
            token.cancel()
            controller.shutdown()
        }
        flow.begin()
        status.microphone = .authorized
        flow.refresh()
        flow.refresh()
        await wait { flow.page.step == .accessibility }
        status.accessibility = true
        flow.refresh()
        flow.refresh()
        await wait { flow.page.step == .keychain }
        await flow.accessKeychain()
        await wait { flow.page.step == nil }
        #expect(
            frames == [
                .init(step: .welcome), .init(step: .microphone),
                .init(step: .microphone, confirmed: true),
                .init(step: .accessibility), .init(step: .accessibility, confirmed: true),
                .init(step: .keychain), .init(step: .keychain, confirmed: true), .init(step: nil)
            ])
    }

    @Test func previouslySilentGrantCannotSurviveDenialEvenWithTheSameMetadata() async throws {
        let stamp = KeychainRevision(id: Data([2]), modified: Date(), rules: [])
        let granted = OSAllocatedUnfairLock(initialState: true)
        let keys = ProviderKey(
            readItem: { _ in "fixture" }, writeItem: { _, _ in },
            silentRead: { _ in
                guard granted.withLock({ $0 }) else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecAuthFailed))
                }
                return "fixture"
            }, revision: { _ in stamp })
        try await keys.prepare(for: "soniox", allowInteraction: true).get()
        granted.withLock { $0 = false }
        await #expect(throws: NSError.self) { try await keys.revalidate(for: "soniox").get() }
        await #expect(throws: NSError.self) { try await keys.read(for: "soniox") }
    }

    @Test func revokingPermissionDuringConfirmationCancelsThePendingSlide() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        var status = PermissionStatus(microphone: .notDetermined, accessibility: false)
        let flow = OnboardingFlow(
            controller: DictationController(settings: VoiceSettings(defaults: defaults)),
            defaults: defaults, keys: TestKeychain().makeStore()
        ) { status }
        flow.begin()
        status.microphone = .authorized
        flow.refresh()
        #expect(flow.page == OnboardingPageState(step: .microphone, confirmed: true))
        status.microphone = .denied
        flow.refresh()
        try await Task.sleep(for: .milliseconds(650))
        #expect(flow.page == OnboardingPageState(step: .microphone))
        #expect(flow.step == .microphone)
    }
}
