import SwiftUI

enum ActivationBinding: Codable, Equatable, Hashable {
    case leftOption
    case rightOption
    case shortcut(code: UInt16, modifiers: UInt64, label: String)

    var title: String {
        switch self {
        case .leftOption: "Left Option"
        case .rightOption: "Right Option"
        case .shortcut(_, _, let label): label
        }
    }
}

@MainActor
final class VoiceSettings: ObservableObject {
    @Published var recordingBinding = false
    private let defaults: UserDefaults
    @Published private(set) var terms: [String]
    @Published var binding: ActivationBinding {
        didSet { defaults.set(try? JSONEncoder().encode(binding), forKey: "activationKey") }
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
        providerID = defaults.string(forKey: "providerID") ?? "soniox"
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
