import SwiftUI

struct ErrorsView: View {
    @ObservedObject var history: ErrorHistory
    var pasteboard: NSPasteboard = .general

    var body: some View {
        let entries = history.entries
        VStack(alignment: .leading, spacing: 22) {
            Text("Errors").font(.title.bold())
            if history.storageUnavailable {
                HStack(spacing: 12) {
                    Label(
                        "Error history storage is unavailable.",
                        systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Retry", action: history.retry)
                        .accessibilityIdentifier("errors.retry")
                }
                .padding(14).fireSurface()
            }
            if entries.isEmpty {
                if !history.storageUnavailable {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(FireAppearance.accent)
                            .accessibilityHidden(true)
                        Text("No errors recorded").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                    .fireSurface()
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(entry.source).font(.headline)
                                    Spacer()
                                    Text(
                                        entry.timestamp.formatted(
                                            date: .abbreviated, time: .standard)
                                    )
                                    .font(.caption).foregroundStyle(.secondary)
                                    Button {
                                        pasteboard.clearContents()
                                        pasteboard.setString(entry.supportDetails, forType: .string)
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                    }
                                    .buttonStyle(.borderless)
                                    .accessibilityIdentifier("errors.copy.\(entry.id)")
                                    .help("Copy error details")
                                    .accessibilityLabel("Copy error details")
                                }
                                Text(entry.message)
                                    .accessibilityIdentifier("errors.message.\(entry.id)")
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .textSelection(.enabled)
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            if entry.id != entries.last?.id { Divider() }
                        }
                    }.fireSurface().padding(1)
                }
                if history.hasOlder || history.hasNewer {
                    HStack {
                        Button("Newer", action: history.loadNewer).disabled(!history.hasNewer)
                            .accessibilityIdentifier("errors.newer")
                        Spacer()
                        Button("Older", action: history.loadOlder).disabled(!history.hasOlder)
                            .accessibilityIdentifier("errors.older")
                    }
                }
            }
        }.padding(26)
    }
}
