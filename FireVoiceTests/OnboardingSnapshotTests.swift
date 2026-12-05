import SnapshotTesting
import SwiftUI
import Testing

@testable import FireVoice

@MainActor
struct OnboardingSnapshotTests {
    @Test func screens() {
        for step in OnboardingStep.allCases {
            for dark in [false, true] {
                let view = OnboardingPage(
                    step: step, microphone: .notDetermined, busy: false,
                    message: nil, reduceMotion: true, perform: {}, refresh: {}
                )
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: 840, height: 570)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame.size = NSSize(width: 840, height: 570)
                host.layoutSubtreeIfNeeded()
                assertSnapshot(
                    of: host, as: .image, named: step.rawValue + (dark ? "-dark" : "-light"))
            }
        }
    }

    @Test func grantConfirmationKeepsTheIllustrationAndTextInPlace() throws {
        var distinctPages = Set<Data>()
        for step in [OnboardingStep.microphone, .accessibility, .keychain] {
            let before = try contentImage(step, confirmed: false)
            distinctPages.insert(before)
            let after = try contentImage(step, confirmed: true)
            #expect(
                before == after, "Grant feedback moved the content on the \(step.rawValue) screen.")
        }
        #expect(distinctPages.count == 3, "Each comparison must contain its own rendered page.")
    }

    private func contentImage(_ step: OnboardingStep, confirmed: Bool) throws -> Data {
        let view = OnboardingPage(
            step: step, microphone: .authorized,
            busy: false, message: nil, reduceMotion: true, confirmed: confirmed, perform: {},
            refresh: {}
        )
        .environment(\.colorScheme, .light).frame(width: 840, height: 570)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        host.frame.size = NSSize(width: 840, height: 570)
        host.layoutSubtreeIfNeeded()
        // The confirmation belongs in the 72-point footer. Compare everything above it.
        let content = NSRect(x: 0, y: host.isFlipped ? 0 : 72, width: 840, height: 498)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: content))
        host.cacheDisplay(in: content, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}
