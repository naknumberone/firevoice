import SwiftUI

struct DictionaryView: View {
    @ObservedObject var settings: VoiceSettings
    @State private var editing = false
    @State private var original: String?
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                Text("Dictionary").font(.title.bold())
                Spacer()
                Button {
                    edit(nil)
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
                                    term: term, edit: { edit(term) },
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
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 18) {
                Text(original == nil ? "Add Term" : "Edit Term").font(.title2.bold())
                TextField("Term", text: $draft).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        if settings.saveTerm(draft, replacing: original) { editing = false }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(FireActionStyle())
                    .disabled(!settings.canSave(draft, replacing: original))
                }
            }.padding(24).frame(width: 340).background(FireAppearance.page)
        }
    }

    private func edit(_ term: String?) {
        original = term
        draft = term ?? ""
        editing = true
    }
}

private struct TermRow: View {
    let term: String
    let edit: () -> Void
    let remove: () -> Void
    @State private var confirmingRemoval = false

    var body: some View {
        HStack(spacing: 14) {
            Text(term).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Group {
                Button("Edit", action: edit)
                Button("Remove") { confirmingRemoval = true }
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
