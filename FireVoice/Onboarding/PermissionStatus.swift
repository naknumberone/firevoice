import AVFoundation
import AppKit
@preconcurrency import ApplicationServices

struct PermissionStatus: Equatable {
    var microphone: AVAuthorizationStatus
    var accessibility: Bool

    static func current() -> Self {
        Self(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio),
            accessibility: AXIsProcessTrusted())
    }

    @MainActor
    static func openPrivacy(_ pane: String) {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane)
        {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    func requestMicrophone() async {
        switch microphone {
        case .notDetermined: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .denied: Self.openPrivacy("Microphone")
        default: break
        }
    }
}
