import Foundation
import Security
import Testing
import os

@testable import FireVoice

@MainActor
struct DefaultsMigrationTests {
    @Test(arguments: [
        (["soniox"], "soniox", LivePolicy.always),
        (["openai"], "openai", .never),
        (["openai", "soniox"], "openai", .never),
        ([], "openai", .never)
    ])
    func migratesAtKeychainSetupAndRestoresTheRoute(
        items: [String], provider: String, policy: LivePolicy
    ) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(1, forKey: "firstLaunchOnboarding.v1")
        let settings = VoiceSettings(defaults: defaults)
        let metadata = OSAllocatedUnfairLock(initialState: [String]())
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let keys = ProviderKey(
            readItem: { id in
                reads.withLock { $0.append(id) }
                return ""
            }, writeItem: { _, _ in },
            containsItem: { id in
                metadata.withLock { $0.append(id) }
                return items.contains(id)
            })
        let controller = DictationController(settings: settings)
        defer { controller.shutdown() }
        let flow = OnboardingFlow(controller: controller, defaults: defaults, keys: keys) {
            PermissionStatus(microphone: .authorized, accessibility: true)
        }
        flow.refresh()
        #expect(flow.step == .keychain)
        #expect(metadata.withLock { $0.isEmpty })
        #expect(reads.withLock { $0.isEmpty })
        await flow.accessKeychain()
        #expect(flow.step == nil)
        #expect(reads.withLock { $0 } == [provider])
        #expect(settings.providerID == provider)
        #expect(settings.livePolicy == policy)
        let previousProbes = metadata.withLock { $0 }
        let restored = VoiceSettings(defaults: defaults)
        try await restored.resolveTranscriptionDefaults(using: keys)
        #expect(metadata.withLock { $0 } == previousProbes)
        #expect(restored.providerID == provider)
        #expect(restored.livePolicy == policy)
    }

    @Test func preOnboardingPreferencesKeepTheExplicitLivePolicy() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["a term"], forKey: "dictionary")
        defaults.set("handsFree", forKey: "livePolicy")
        let settings = VoiceSettings(defaults: defaults)
        #expect(settings.providerID == "soniox")
        #expect(settings.livePolicy == .handsFree)
        defaults.set(2, forKey: "firstLaunchOnboarding.v1")
        let restored = VoiceSettings(defaults: defaults)
        #expect(restored.providerID == "soniox")
        #expect(restored.livePolicy == .handsFree)
    }

    @Test func retriesUnavailableMetadataAndPreservesAnExplicitProvider() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(2, forKey: "firstLaunchOnboarding.v1")
        defaults.set("openai", forKey: "providerID")
        let locked = OSAllocatedUnfairLock(initialState: true)
        let keys = ProviderKey(
            readItem: { _ in
                Issue.record("Migration requested a password")
                return ""
            }, writeItem: { _, _ in },
            containsItem: { id in
                if locked.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
                return id == "soniox"
            })
        let settings = VoiceSettings(defaults: defaults)
        await #expect(throws: CocoaError.self) {
            try await settings.resolveTranscriptionDefaults(using: keys)
        }
        #expect(defaults.object(forKey: "livePolicy") == nil)
        locked.withLock { $0 = false }
        try await settings.resolveTranscriptionDefaults(using: keys)
        #expect(settings.providerID == "openai")
        #expect(settings.livePolicy == .always)
    }

    @Test func metadataLookupFindsAKeyWithoutUnlockingItsKeychain() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("fixture.keychain").path
        let password = UUID().uuidString
        var item: SecKeychain?
        try #require(
            SecKeychainCreate(path, UInt32(password.utf8.count), password, false, nil, &item)
                == errSecSuccess)
        let keychain = try #require(item)
        defer { SecKeychainDelete(keychain) }
        let service = "local.firevoice.FireVoice.transcription"
        let provider = UUID().uuidString
        #expect(try !KeychainItem.exists(for: provider, in: keychain))
        try #require(
            SecKeychainAddGenericPassword(
                keychain, UInt32(service.utf8.count), service, UInt32(provider.utf8.count),
                provider,
                7, "fixture", nil) == errSecSuccess)
        try #require(SecKeychainLock(keychain) == errSecSuccess)
        #expect(try KeychainItem.exists(for: provider, in: keychain))
        #expect(try !KeychainItem.exists(for: "absent", in: keychain))
        var status: SecKeychainStatus = 0
        try #require(SecKeychainGetStatus(keychain, &status) == errSecSuccess)
        #expect(status & UInt32(kSecUnlockStateStatus) == 0)
    }

    @Test func metadataFailureStillAllowsExplicitAccessAndARetryOnNextLaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(2, forKey: "firstLaunchOnboarding.v1")
        let unavailable = OSAllocatedUnfairLock(initialState: true)
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let keys = ProviderKey(
            readItem: { id in
                reads.withLock { $0.append("button " + id) }
                return ""
            }, writeItem: { _, _ in },
            silentRead: { id in
                reads.withLock { $0.append("silent " + id) }
                return ""
            },
            containsItem: { id in
                if unavailable.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
                return id == "soniox"
            })
        let controller = DictationController(settings: VoiceSettings(defaults: defaults))
        defer { controller.shutdown() }
        let allowed = PermissionStatus(microphone: .authorized, accessibility: true)
        let flow = OnboardingFlow(controller: controller, defaults: defaults, keys: keys) {
            allowed
        }
        flow.refresh()
        try await waitFor { flow.step == .keychain }
        #expect(reads.withLock { $0.isEmpty })
        await flow.accessKeychain()
        #expect(flow.step == nil)
        #expect(reads.withLock { $0 } == ["button openai"])
        #expect(defaults.object(forKey: "providerID") == nil)
        #expect(defaults.object(forKey: "livePolicy") == nil)
        unavailable.withLock { $0 = false }
        let next = DictationController(settings: VoiceSettings(defaults: defaults))
        defer { next.shutdown() }
        let resumed = OnboardingFlow(controller: next, defaults: defaults, keys: keys) { allowed }
        resumed.refresh()
        try await waitFor { next.inputAvailable }
        #expect(reads.withLock { $0 } == ["button openai", "silent soniox"])
        #expect(next.settings.providerID == "soniox")
        #expect(next.settings.livePolicy == .always)
    }
}
