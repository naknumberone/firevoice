import SwiftUI

struct DictionaryView: View {
    @ObservedObject var settings: VoiceSettings
    @State private var selection: String?
    @State private var editing = false
    @State private var original: String?
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Dictionary").font(.largeTitle.bold())
            Text("Terms").font(.headline)
            List(settings.terms, id: \.self, selection: $selection) { term in
                Text(term).font(.body.monospaced()).tag(term)
            }
            .overlay {
                if settings.terms.isEmpty {
                    Label("No terms", systemImage: "text.book.closed").foregroundStyle(.secondary)
                }
            }
            .border(.quaternary)
            HStack {
                Button {
                    edit(nil)
                } label: {
                    Label("Add Term", systemImage: "plus")
                }
                Button("Edit") { edit(selection) }.disabled(selection == nil)
                Spacer()
                Button(role: .destructive) {
                    if let selection { settings.removeTerm(selection) }
                    selection = nil
                } label: {
                    Label("Remove", systemImage: "minus.circle")
                }
                .disabled(selection == nil)
            }
        }
        .padding(24)
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 16) {
                Text(original == nil ? "Add Term" : "Edit Term").font(.headline)
                TextField("Term", text: $draft)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        if settings.saveTerm(draft, replacing: original) {
                            selection = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            editing = false
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!settings.canSave(draft, replacing: original))
                }
            }.padding(24).frame(width: 320)
        }
    }

    private func edit(_ term: String?) {
        original = term
        draft = term ?? ""
        editing = true
    }
}
