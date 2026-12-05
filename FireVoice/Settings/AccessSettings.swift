import AVFoundation
@preconcurrency import ApplicationServices
import SwiftUI

struct AccessSettings: View {
    let refreshKeyboard: () -> ActivationMonitor.Mode
    @State private var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @State private var accessibility = AXIsProcessTrusted()
    @State private var inputMonitoring = CGPreflightListenEventAccess()
    @State private var keyboard = ActivationMonitor.Mode.unavailable

    var body: some View {
        SettingsCard("Permissions") {
            LabeledContent("Global shortcut") {
                switch keyboard {
                case .active: Label("Ready", systemImage: "checkmark")
                case .listenOnly: Text("Listening only")
                case .unavailable:
                    Text("Unavailable")
                    Button("Retry") { refresh() }
                }
            }
            .padding(14)
            if keyboard == .unavailable {
                Divider()
                LabeledContent("Input Monitoring") {
                    if inputMonitoring {
                        Image(systemName: "checkmark")
                    } else {
                        Button("Allow…") {
                            if !CGRequestListenEventAccess() { openPrivacy("ListenEvent") }
                            refresh()
                        }
                    }
                }.padding(14)
            }
            Divider()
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
                        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
                        openPrivacy("Accessibility")
                        refresh()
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
        inputMonitoring = CGPreflightListenEventAccess()
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        keyboard = refreshKeyboard()
    }

    private func openPrivacy(_ name: String) {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + name)
        {
            NSWorkspace.shared.open(url)
        }
    }
}
