import SwiftUI

@main
struct FireVoiceApp: App {
    var body: some Scene {
        Window("Fire Voice", id: "main") {
            Label("Fire Voice", systemImage: "waveform")
                .font(.title)
                .padding(48)
        }
        .windowResizability(.contentSize)
    }
}
