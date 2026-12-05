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
                    step: step, microphone: .notDetermined, provider: "Soniox", busy: false,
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
}
