import AVFoundation
@preconcurrency import ApplicationServices
import SwiftUI

struct AccessSettings: View {
    @State private var permissions = PermissionStatus.current()

    var body: some View {
        SettingsCard("Permissions") {
            LabeledContent("Microphone") {
                if permissions.microphone == .authorized {
                    Image(systemName: "checkmark")
                } else {
                    Button("Allow…") {
                        Task {
                            await permissions.requestMicrophone()
                            refresh()
                        }
                    }
                }
            }
            .padding(14)
            Divider()
            LabeledContent("Accessibility") {
                if permissions.accessibility {
                    Image(systemName: "checkmark")
                } else {
                    Button("Open Settings…") {
                        PermissionStatus.openPrivacy("Accessibility")
                    }
                }
            }.padding(14)
        }
        .onAppear { refresh() }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in refresh() }
    }

    private func refresh() {
        permissions = .current()
    }
}
