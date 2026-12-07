import SwiftUI
import Testing
import os

@testable import FireVoice

@MainActor
struct SettingsTests {
    @Test func openingAndSwitchingTheProviderPickerKeepsBothCredentialFieldsEmpty() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        let controller = DictationController(settings: settings)
        // Both keys have already been granted for this session. Switching dictation can
        // check their revision, but displaying the form must never read a saved secret.
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let revision = KeychainRevision(id: Data([1]), modified: Date(), rules: [])
        let keys = ProviderKey(
            readItem: { id in
                reads.withLock { $0.append(id) }
                return "saved-\(id)-secret"
            }, writeItem: { _, _ in },
            silentRead: { id in
                reads.withLock { $0.append(id) }
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
            }, revision: { _ in revision })
        for id in ["openai", "soniox"] {
            try await keys.prepare(for: id, allowInteraction: true).get()
        }
        controller.startInput(keys: keys, preparedProvider: "openai")
        defer { controller.shutdown() }
        reads.withLock { $0.removeAll() }

        let screen = HostedControls(SettingsView(settings: settings, controller: controller))
        defer { screen.close() }
        try await screen.press("settings.Dictation")
        let input = try await screen.element("credentials.openai")
        let save = try await screen.element("credentials.save")
        #expect(save.enabled == false)
        try screen.enterDraft("unsaved draft", in: input)
        try await waitFor { save.enabled == true }
        #expect(reads.withLock { $0 }.isEmpty)
        for (name, id) in [("Soniox", "soniox"), ("OpenAI", "openai")] {
            try await screen.selectProvider(name)
            _ = try await screen.element("credentials.\(id)")
            try await waitFor { controller.inputAvailable && settings.providerID == id }
            let newSave = try await screen.element("credentials.save")
            #expect(newSave.enabled == false)
            #expect(VoiceSettings(defaults: defaults).providerID == id)
            #expect(reads.withLock { $0 }.isEmpty)
        }
    }

    @Test func freshInstallUsesRecordedOpenAI() throws {
        try withDefaults { defaults in
            let settings = VoiceSettings(defaults: defaults)
            #expect(settings.providerID == "openai")
            #expect(settings.livePolicy == .never)
        }
    }

    @Test(arguments: LivePolicy.allCases)
    func restoresTheSelectedLivePolicy(_ policy: LivePolicy) throws {
        try withDefaults { defaults in
            VoiceSettings(defaults: defaults).livePolicy = policy
            #expect(VoiceSettings(defaults: defaults).livePolicy == policy)
        }
    }

    @Test(arguments: ["useEffect", "  useEffect ", " \n"])
    func invalidDictionaryEntryLeavesTheOriginalTerm(_ value: String) throws {
        try withDefaults { defaults in
            let settings = VoiceSettings(defaults: defaults)
            try #require(settings.saveTerm("useEffect", replacing: nil))
            #expect(!settings.saveTerm(value, replacing: nil))
            #expect(VoiceSettings(defaults: defaults).terms == ["useEffect"])
        }
    }

    @Test func savingTrimsOnlySurroundingWhitespace() throws {
        try withDefaults { defaults in
            #expect(VoiceSettings(defaults: defaults).saveTerm("  getByTestId ", replacing: nil))
            #expect(VoiceSettings(defaults: defaults).terms == ["getByTestId"])
        }
    }

    @Test func renamingPersistsTheReplacement() throws {
        try withDefaults { defaults in
            let settings = VoiceSettings(defaults: defaults)
            try #require(settings.saveTerm("useEffect", replacing: nil))
            #expect(settings.saveTerm("getByTestId", replacing: "useEffect"))
            #expect(VoiceSettings(defaults: defaults).terms == ["getByTestId"])
        }
    }

    @Test func removingPersistsTheDeletion() throws {
        try withDefaults { defaults in
            let settings = VoiceSettings(defaults: defaults)
            try #require(settings.saveTerm("useEffect", replacing: nil))
            settings.removeTerm("useEffect")
            #expect(VoiceSettings(defaults: defaults).terms.isEmpty)
        }
    }

    @Test func cancellingRemovalKeepsTheSelectedTerm() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        try #require(settings.saveTerm("keepMe", replacing: nil))
        let screen = HostedControls(
            SettingsView(settings: settings, controller: DictationController(settings: settings)))
        defer { screen.close() }
        try await screen.press("dictionary.remove.keepMe")
        let dialog = try await screen.sheet()
        let cancel = try #require(
            screen.elements(in: dialog).first {
                $0.role == .button && [$0.label, $0.title].contains("Cancel")
            })
        #expect(cancel.enabled == true)
        dialog.cancelOperation(nil)
        try await waitFor { screen.window.attachedSheet == nil }
        #expect(settings.terms == ["keepMe"])
        _ = try await screen.element("dictionary.remove.keepMe")
    }

    @Test(arguments: ["openai", "soniox"])
    func editingShowsOnlyTheSelectedProvidersWarning(_ provider: String) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = VoiceSettings(defaults: defaults)
        settings.providerID = provider
        let term = "Array<Element>"
        try #require(settings.saveTerm(term, replacing: nil))
        let screen = HostedControls(
            SettingsView(settings: settings, controller: DictationController(settings: settings)))
        defer { screen.close() }
        try await screen.press("dictionary.edit.\(term)")
        let sheet = try await screen.sheet()
        let title = try await screen.element("dictionary.editor.title", in: sheet)
        #expect(title.value as? String == "Edit Term")
        let draft = try await screen.element("dictionary.draft", in: sheet)
        #expect(draft.value as? String == term)
        let warning = screen.elements(in: sheet).first { $0.identifier == "dictionary.warning" }
        if provider == "openai" {
            #expect(
                warning?.value as? String
                    == "OpenAI dictionary terms cannot contain line breaks or angle brackets.")
        } else {
            #expect(warning == nil)
        }
    }

    private func withDefaults(_ run: (UserDefaults) throws -> Void) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try run(defaults)
    }
}

@MainActor
extension HostedControls {
    fileprivate func enterDraft(_ draft: String, in control: HostedControl) throws {
        let field = try #require((control.object as? NSCell)?.controlView as? NSSecureTextField)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(draft, replacementRange: editor.selectedRange())
    }

    fileprivate func selectProvider(_ title: String) async throws {
        let picker = try await element("dictation.provider")
        let selection = ProviderMenuSelection(title: title)
        NotificationCenter.default.addObserver(
            selection, selector: #selector(ProviderMenuSelection.menuOpened),
            name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { NotificationCenter.default.removeObserver(selection) }
        defer { selection.menu?.cancelTrackingWithoutAnimation() }
        try #require(picker.press())
        try await waitFor { selection.selected != nil }
        try #require(selection.selected == true, "Provider menu has no item named \(title)")
    }
}

@MainActor
private final class ProviderMenuSelection: NSObject {
    let title: String
    private(set) var selected: Bool?
    weak var menu: NSMenu?

    init(title: String) { self.title = title }

    @objc func menuOpened(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let index = menu.indexOfItem(withTitle: title)
        self.menu = menu
        // The menu starts its tracking loop after the notification. Send the actual
        // item's action and finish tracking once that loop can process cancellation.
        RunLoop.main.perform(inModes: [.eventTracking, .modalPanel, .default]) { [self] in
            MainActor.assumeIsolated {
                guard let menu = self.menu else { return }
                defer { menu.cancelTrackingWithoutAnimation() }
                selected = index >= 0
                if index >= 0 { menu.performActionForItem(at: index) }
            }
        }
    }
}
