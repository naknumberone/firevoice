import SwiftUI

struct HistoryView: View {
    @ObservedObject var store: DictationHistory
    let providerName: (String) -> String
    let retry: (HistoryEntry) async -> Void
    @StateObject private var playback = HistoryPlayback()

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("History").font(.title.bold())
            if let message = store.storageError {
                Label(message, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled).padding(14).fireSurface()
            }
            if store.entries.isEmpty {
                if store.storageError == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(FireAppearance.accent)
                            .frame(width: 50, height: 50)
                            .background(FireAppearance.selection, in: Circle())
                            .accessibilityHidden(true)
                        Text("No dictations yet").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                    .fireSurface()
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 21) {
                        ForEach(store.entries) { entry in
                            HistoryRow(
                                entry: entry, provider: providerName(entry.providerID),
                                retrying: store.retrying.contains(entry.id), playback: playback,
                                audioURL: store.audioURL(for: entry),
                                retry: { await retry(entry) }, delete: { store.delete(entry) })
                        }
                        if store.hasOlder {
                            Button("Show Older", action: store.loadOlder)
                                .accessibilityIdentifier("history.older")
                        }
                    }.padding(1)
                }
            }
        }
        .padding(26)
        .onDisappear { playback.stop() }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let provider: String
    let retrying: Bool
    @ObservedObject var playback: HistoryPlayback
    let audioURL: URL
    let retry: () async -> Void
    let delete: () -> Void
    @State private var confirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 5) {
                Text(entry.date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                Text("·").accessibilityHidden(true)
                Text(
                    Duration.seconds(entry.duration),
                    format: .time(
                        pattern: entry.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)
                )
                .monospacedDigit()
                .accessibilityLabel(Text(Duration.seconds(entry.duration), format: .units()))
                Text("·").accessibilityHidden(true)
                Text(provider)
                Spacer(minLength: 4)
                actions.fixedSize()
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                if let transcript = entry.transcript {
                    Text(transcript).font(.system(size: 15, weight: .medium)).lineSpacing(3)
                        .textSelection(.enabled)
                } else {
                    Label(
                        retrying ? "Retrying…" : "Transcription failed",
                        systemImage: retrying ? "hourglass" : "exclamationmark.circle"
                    )
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(FireAppearance.accent)
                    Text(entry.message).textSelection(.enabled)
                    if playback.failedID == entry.id {
                        Text("This recording could not be played.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 17).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fireSurface()
            .padding(.leading, 12)
        }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            if let transcript = entry.transcript {
                action("Copy", symbol: "doc.on.doc", identifier: "copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(transcript, forType: .string)
                }
            } else {
                let playing = playback.playingID == entry.id
                action(
                    playing ? "Stop" : "Play", symbol: playing ? "stop" : "play", identifier: "play"
                ) {
                    playback.toggle(id: entry.id, url: audioURL)
                }
                action("Retry", symbol: "arrow.clockwise", identifier: "retry") {
                    playback.stop(ifPlaying: entry.id)
                    Task { await retry() }
                }
            }
            action("Delete", symbol: "trash", identifier: "delete") { confirmingDelete = true }
                .confirmationDialog(
                    entry.transcript == nil ? "Delete this recording?" : "Delete this transcript?",
                    isPresented: $confirmingDelete
                ) {
                    Button("Delete", role: .destructive) {
                        playback.stop(ifPlaying: entry.id)
                        delete()
                    }
                }
        }
        .disabled(retrying)
        .opacity(retrying ? 0.4 : 1)
    }

    private func action(
        _ title: LocalizedStringKey, symbol: String, identifier: String,
        perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(title))
        .help(Text(title))
        .accessibilityIdentifier("history.\(identifier).\(entry.id)")
    }
}

@MainActor
private final class HistoryPlayback: NSObject, ObservableObject, NSSoundDelegate {
    @Published private(set) var playingID: UUID?
    @Published private(set) var failedID: UUID?
    private var sound: NSSound?

    func toggle(id: UUID, url: URL) {
        let alreadyPlaying = playingID == id
        stop()
        failedID = nil
        guard !alreadyPlaying else { return }
        guard let sound = NSSound(contentsOf: url, byReference: true) else {
            failedID = id
            return
        }
        sound.delegate = self
        guard sound.play() else {
            failedID = id
            return
        }
        self.sound = sound
        playingID = id
    }

    func stop(ifPlaying id: UUID) {
        if playingID == id { stop() }
    }

    func stop() {
        sound?.delegate = nil
        sound?.stop()
        sound = nil
        playingID = nil
    }

    func sound(_ sound: NSSound, didFinishPlaying success: Bool) {
        guard sound === self.sound else { return }
        if !success { failedID = playingID }
        self.sound = nil
        playingID = nil
    }
}
