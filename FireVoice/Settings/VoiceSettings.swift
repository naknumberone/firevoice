import SwiftUI

enum LivePolicy: String, CaseIterable {
    case never, handsFree, always

    func usesLive(handsFree: Bool) -> Bool {
        self == .always || (self == .handsFree && handsFree)
    }

    var title: String {
        switch self {
        case .never: "Never"
        case .handsFree: "Hands-free only"
        case .always: "Always"
        }
    }
}

@MainActor
final class VoiceSettings: ObservableObject {
    @Published var recordingBinding = false
    var captureRecordingEvent: ((CGEventType, CGEvent) -> Bool)?
    private let defaults: UserDefaults
    @Published private(set) var terms: [String]
    @Published var binding: ActivationBinding {
        didSet { defaults.set(try? JSONEncoder().encode(binding), forKey: "activationKey") }
    }
    @Published var livePolicy: LivePolicy {
        didSet { defaults.set(livePolicy.rawValue, forKey: "livePolicy") }
    }
    @Published var providerID: String {
        didSet { defaults.set(providerID, forKey: "providerID") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        terms = defaults.stringArray(forKey: "dictionary") ?? []
        binding =
            defaults.data(forKey: "activationKey").flatMap {
                try? JSONDecoder().decode(ActivationBinding.self, from: $0)
            } ?? .leftOption
        livePolicy =
            defaults.string(forKey: "livePolicy").flatMap(LivePolicy.init(rawValue:)) ?? .never
        providerID = defaults.string(forKey: "providerID") ?? "openai"
        // Saved settings without an onboarding marker predate the change of defaults.
        if defaults.object(forKey: "firstLaunchOnboarding.v1") == nil,
            ["activationKey", "dictionary", "providerID", "livePolicy"].contains(where: {
                defaults.object(forKey: $0) != nil
            })
        {
            persistMissingDefaults(legacy: true)
        }
    }

    func resolveTranscriptionDefaults(using keys: ProviderKey) async throws {
        guard
            defaults.object(forKey: "providerID") == nil
                || defaults.object(forKey: "livePolicy") == nil
        else { return }
        // The two releases share an onboarding marker and did not store their implicit selections.
        // A Soniox-only credential is evidence for the older route. Both or neither is ambiguous.
        let legacy = try await keys.hasOnlySonioxCredential()
        persistMissingDefaults(legacy: legacy)
    }

    private func persistMissingDefaults(legacy: Bool) {
        if defaults.object(forKey: "providerID") == nil {
            providerID = legacy ? "soniox" : "openai"
        }
        if defaults.object(forKey: "livePolicy") == nil { livePolicy = legacy ? .always : .never }
    }

    func canSave(_ value: String, replacing original: String?) -> Bool {
        let term = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !term.isEmpty && (term == original || !terms.contains(term))
    }

    @discardableResult
    func saveTerm(_ value: String, replacing original: String?) -> Bool {
        guard canSave(value, replacing: original) else { return false }
        let term = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let original, let index = terms.firstIndex(of: original) {
            terms[index] = term
        } else {
            terms.append(term)
        }
        terms.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        defaults.set(terms, forKey: "dictionary")
        return true
    }

    func removeTerm(_ term: String) {
        terms.removeAll { $0 == term }
        defaults.set(terms, forKey: "dictionary")
    }
}
