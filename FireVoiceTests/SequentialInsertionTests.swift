import AppKit
import Testing

@testable import FireVoice

@MainActor
struct SequentialInsertionTests {
    @Test func equalContentsInADifferentFieldCannotAdoptAnotherFieldsEdit() async throws {
        let first = FakeDestination()
        let other = FakeDestination()
        let previous = try #require(TextInsertion(destination: first))
        let next = try #require(TextInsertion(destination: other))
        #expect(await previous.finish("first"))
        other.state = first.state
        next.followFinalEdit(by: previous)
        #expect(!(await next.finish("second")))
        #expect(other.writes == 0)
    }

    enum FocusChange: CaseIterable { case none, window, document, field }

    @Test(arguments: FocusChange.allCases)
    func accessibilityCapturesFollowEditsOnlyInTheOriginalField(change: FocusChange) async throws {
        let editor = FocusedEditor()
        let previous = try #require(editor.capture())
        editor.focus(change)
        let next = try #require(editor.capture())
        editor.focus(.none)
        try #require(await previous.finish("first"))
        // Each candidate reports identical contents and caret, including foreign documents.
        editor.focus(change)
        let adopted = next.followFinalEdit(by: previous)
        #expect(adopted == (change == .none))
        #expect(await next.finish(" second") == (change == .none))
        #expect(editor.text == (change == .none ? "first second" : "first"))
        #expect(editor.writes == (change == .none ? 2 : 1))
    }

    @Test func secureAccessibilityFieldRejectsCaptureAndAnAlreadyArmedWrite() async throws {
        let editor = FocusedEditor()
        let armed = try #require(editor.capture())
        editor.secureField = true
        #expect(editor.capture() == nil)
        #expect(!(await armed.finish("secret")))
        #expect(editor.text.isEmpty)
        #expect(editor.writes == 0)
    }

    @Test func aSelectionChangedAfterTheFirstEditKeepsTheNextRecordingOut() async throws {
        let field = FakeDestination()
        let previous = try #require(TextInsertion(destination: field))
        let next = try #require(TextInsertion(destination: field))
        #expect(await previous.finish("first"))
        field.state = FieldState(value: "first", range: NSRange(location: 0, length: 5))
        next.followFinalEdit(by: previous)
        #expect(!(await next.finish("second")))
        #expect(field.state?.value == "first")
        #expect(field.writes == 1)
    }

    @Test func returningToTheOriginalSnapshotAfterFocusLossCannotResumeDictation() async throws {
        let field = FakeDestination()
        let initial = field.state
        let previous = try #require(TextInsertion(destination: field))
        let next = try #require(TextInsertion(destination: field))
        #expect(await previous.finish("first"))
        field.state = nil
        next.followFinalEdit(by: previous)
        field.state = initial
        #expect(!(await next.finish("second")))
        #expect(field.writes == 1)
    }

    @Test(arguments: [false, true])
    func armedRecordingFollowsThePreviousFinalInTheSameField(promotedDuringWrite: Bool)
        async throws
    {
        let settings = VoiceSettings(
            defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        settings.providerID = "soniox"
        settings.livePolicy = .always
        let first = MemorySession()
        first.sendFinal = false
        let second = MemorySession()
        second.sendFinal = false
        let field = FakeDestination()
        field.state = FieldState(value: "Use old!", range: NSRange(location: 4, length: 3))
        let panel = SilentPanel()
        let controller = DictationController(
            settings: settings, providers: [StubProvider(sessions: [first, second])],
            panel: panel, microphone: { StubMicrophone {} }, secureInput: { false },
            insertion: { _ in TextInsertion(destination: field) })

        await controller.prepareTestInput()
        controller.handle(.arm)
        controller.handle(.hold)
        controller.handle(.finish)
        try await first.untilAudioEnds()
        controller.handle(.arm)
        if promotedDuringWrite {
            field.didWrite = {
                field.didWrite = nil
                controller.handle(.hold)
            }
        }
        first.output.continuation.yield(.final("first "))
        try await waitFor { field.state?.value == "Use first !" }
        if !promotedDuringWrite {
            try await waitFor { !panel.isVisible }
            controller.handle(.hold)
        }
        controller.handle(.finish)
        try await second.untilAudioEnds()
        second.output.continuation.yield(.final("finished"))
        try await waitFor { !panel.isVisible }
        #expect(field.state?.value == "Use first finished!")
        #expect(field.writes == 2)
    }
}

@MainActor
private final class FocusedEditor {
    private let pid: pid_t = 999_001
    private var window = AXUIElementCreateApplication(999_002)
    private var field = AXUIElementCreateApplication(999_003)
    private var document = "document-A"
    var secureField = false
    var text = ""
    var writes = 0

    func focus(_ change: SequentialInsertionTests.FocusChange) {
        window = AXUIElementCreateApplication(change == .window ? 999_004 : 999_002)
        field = AXUIElementCreateApplication(change == .field ? 999_005 : 999_003)
        document = change == .document ? "document-B" : "document-A"
    }

    func capture() -> TextInsertion? {
        var access = AccessibilityAccess()
        access.isTrusted = { true }
        access.isSecure = { false }
        access.frontmostPID = { self.pid }
        access.copyAttribute = read
        access.isSettable = { _, key in (.success, key == kAXSelectedTextAttribute) }
        access.setAttribute = { element, key, value in
            guard CFEqual(element, self.field), key == kAXSelectedTextAttribute,
                let replacement = value as? String
            else { return .illegalArgument }
            self.writes += 1
            self.text += replacement
            return .success
        }
        guard let destination = AccessibilityDestination(trace: .standard, access: access) else {
            return nil
        }
        return TextInsertion(destination: destination)
    }

    private func read(_ element: AXUIElement, _ key: String) -> (AXError, CFTypeRef?) {
        switch key {
        case kAXFocusedWindowAttribute: return (.success, window)
        case kAXFocusedUIElementAttribute: return (.success, field)
        case kAXDocumentAttribute where CFEqual(element, window):
            return (.success, document as CFString)
        case kAXRoleAttribute: return (.success, kAXTextFieldRole as CFString)
        case kAXSubroleAttribute:
            return secureField ? (.success, kAXSecureTextFieldSubrole as CFString) : (.noValue, nil)
        case kAXEnabledAttribute: return (.success, kCFBooleanTrue)
        case kAXValueAttribute: return (.success, text as CFString)
        case kAXSelectedTextRangeAttribute:
            var range = CFRange(location: text.utf16.count, length: 0)
            return (.success, AXValueCreate(.cfRange, &range))
        default: return (.attributeUnsupported, nil)
        }
    }
}
