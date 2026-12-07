import SwiftUI

struct DictionaryView: View {
    @ObservedObject var settings: VoiceSettings
    let termIssue: (String) -> String?
    private struct EditorSelection: Identifiable {
        let id = UUID()
        let original: String?
    }

    @State private var editor: EditorSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                Text("Dictionary").font(.title.bold())
                Spacer()
                Button {
                    editor = EditorSelection(original: nil)
                } label: {
                    Label("Add Term", systemImage: "plus")
                }
                .buttonStyle(FireActionStyle())
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("Terms").font(.headline)
                        Text(settings.terms.count, format: .number)
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    if settings.terms.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "text.book.closed")
                                .font(.system(size: 24, weight: .light))
                                .foregroundStyle(FireAppearance.accent)
                                .frame(width: 50, height: 50)
                                .background(FireAppearance.selection, in: Circle())
                                .accessibilityHidden(true)
                            Text("No terms").foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 150)
                        .fireSurface()
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(settings.terms, id: \.self) { term in
                                TermRow(
                                    term: term, issue: termIssue(term),
                                    edit: { editor = EditorSelection(original: term) },
                                    remove: { settings.removeTerm(term) })
                                if term != settings.terms.last { Divider() }
                            }
                        }.fireSurface()
                    }
                }
                .padding(1)
            }
        }
        .padding(26)
        .sheet(item: $editor) { selection in
            TermEditor(settings: settings, original: selection.original, termIssue: termIssue)
        }
    }
}

private struct TermEditor: View {
    @ObservedObject var settings: VoiceSettings
    let original: String?
    let termIssue: (String) -> String?
    @State private var draft: String
    @Environment(\.dismiss) private var dismiss

    init(settings: VoiceSettings, original: String?, termIssue: @escaping (String) -> String?) {
        self.settings = settings
        self.original = original
        self.termIssue = termIssue
        _draft = State(initialValue: original ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(original == nil ? "Add Term" : "Edit Term").font(.title2.bold())
                .accessibilityIdentifier("dictionary.editor.title")
            TextField("Term", text: $draft).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("dictionary.draft")
            if let issue = termIssue(draft.trimmingCharacters(in: .whitespacesAndNewlines)) {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("dictionary.warning")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if settings.saveTerm(draft, replacing: original) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(FireActionStyle())
                .disabled(!settings.canSave(draft, replacing: original))
            }
        }.padding(24).frame(width: 340).background(FireAppearance.page)
    }
}

private struct TermRow: View {
    let term: String
    let issue: String?
    let edit: () -> Void
    let remove: () -> Void
    @State private var confirmingRemoval = false

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading) {
                Text(term).textSelection(.enabled)
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle").font(.caption)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Group {
                Button("Edit", action: edit)
                    .accessibilityIdentifier("dictionary.edit.\(term)")
                Button("Remove") { confirmingRemoval = true }
                    .accessibilityIdentifier("dictionary.remove.\(term)")
                    .confirmationDialog(
                        Text(term), isPresented: $confirmingRemoval, titleVisibility: .visible
                    ) {
                        Button("Remove", role: .destructive, action: remove)
                        Button("Cancel", role: .cancel) {}
                    }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}
