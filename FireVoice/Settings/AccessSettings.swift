import AVFoundation
@preconcurrency import ApplicationServices
import SwiftUI

struct AccessSettings: View {
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var accessibility = AXIsProcessTrusted()

    var body: some View {
        SettingsCard("Permissions") {
            LabeledContent("Microphone") {
                if microphone == .authorized {
                    Image(systemName: "checkmark")
                } else {
                    Button("Allow…") {
                        if microphone == .notDetermined {
                            Task {
                                _ = await AVCaptureDevice.requestAccess(for: .audio)
                                refresh()
                            }
                        } else {
                            openPrivacy("Microphone")
                        }
                    }
                }
            }
            .padding(14)
            Divider()
            LabeledContent("Accessibility") {
                if accessibility {
                    Image(systemName: "checkmark")
                } else {
                    Button("Open Settings…") {
                        openPrivacy("Accessibility")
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
        accessibility = AXIsProcessTrusted()
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    }

    private func openPrivacy(_ name: String) {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + name)
        {
            NSWorkspace.shared.open(url)
        }
    }
}
