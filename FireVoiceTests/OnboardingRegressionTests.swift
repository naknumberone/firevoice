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

    @Test(arguments: [false, true])
    func refreshRevalidatesOneTimeConsent(keyRemoved: Bool) async throws {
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
        defer { controller.shutdown() }
        if keyRemoved {
            version.withLock { $0 = nil }
            flow.refresh()
            try await waitFor { flow.step == .keychain }
            #expect(!controller.inputAvailable)
            #expect(throws: NSError.self) { try keys.read(for: controller.settings.providerID) }
        } else {
            // A second completed metadata probe proves the previous refresh preserved the grant.
            for _ in 0..<2 {
                let previous = inspections.withLock { $0 }
                flow.refresh()
                try await waitFor { inspections.withLock { $0 > previous } }
            }
            #expect(count.withLock { $0 } == 1)
            #expect(try keys.read(for: controller.settings.providerID) == "fixture")
            #expect(flow.step == nil && controller.inputAvailable)
        }
    }

    @Test func eachGrantHoldsTheOutgoingPageThenAdvancesExactlyOnce() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        var status = PermissionStatus(microphone: .notDetermined, accessibility: false)
        let controller = DictationController(settings: VoiceSettings(defaults: defaults))
        let timer = ManualClock()
        let flow = OnboardingFlow(
            controller: controller, defaults: defaults, keys: TestKeychain().makeStore(),
            clock: timer.clock
        ) { status }
        var frames: [OnboardingPageState] = []
        let token = flow.$page.sink { frames.append($0) }
        defer {
            token.cancel()
            controller.shutdown()
        }
        func advanceConfirmation(to step: OnboardingStep?) async throws {
            try await waitFor { timer.sleeperCount == 1 }
            timer.advance(by: .milliseconds(519))
            try #require(timer.sleeperCount == 1 && flow.page.confirmed)
            timer.advance(by: .milliseconds(1))
            try await waitFor { flow.page == OnboardingPageState(step: step) }
        }
        flow.begin()
        status.microphone = .authorized
        flow.refresh()
        flow.refresh()
        try await advanceConfirmation(to: .accessibility)
        status.accessibility = true
        flow.refresh()
        flow.refresh()
        try await advanceConfirmation(to: .keychain)
        await flow.accessKeychain()
        try await advanceConfirmation(to: nil)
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
        #expect(throws: NSError.self) { try keys.read(for: "soniox") }
    }

    @Test func revokingPermissionDuringConfirmationCancelsThePendingSlide() async throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        var status = PermissionStatus(microphone: .notDetermined, accessibility: false)
        let timer = ManualClock()
        let flow = OnboardingFlow(
            controller: DictationController(settings: VoiceSettings(defaults: defaults)),
            defaults: defaults, keys: TestKeychain().makeStore(), clock: timer.clock
        ) { status }
        flow.begin()
        status.microphone = .authorized
        flow.refresh()
        #expect(flow.page == OnboardingPageState(step: .microphone, confirmed: true))
        try await waitFor { timer.sleeperCount == 1 }
        status.microphone = .denied
        flow.refresh()
        timer.advance(by: .seconds(1))
        try await waitFor { timer.sleeperCount == 0 }
        #expect(flow.page == OnboardingPageState(step: .microphone))
        #expect(flow.step == .microphone)
    }
}
