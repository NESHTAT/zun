import SwiftUI

struct ProjectNoteEdit: Identifiable {
    let id = UUID()
    let project: UUID
    let original: LocalProject.Note?
    var name: String
    var content: String

    init(project: UUID, original: LocalProject.Note? = nil) {
        self.project = project
        self.original = original
        name = original?.name ?? ""
        content = original?.content ?? ""
    }

    var changed: Bool {
        !name.utf8.elementsEqual((original?.name ?? "").utf8) ||
        !content.utf8.elementsEqual((original?.content ?? "").utf8)
    }

    var valid: Bool {
        content.utf8.count <= LocalDocument.maxInput && name.count <= 255 &&
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        content.contains { !$0.isWhitespace }
    }

    struct Conflict: Error {}

    func save(to file: URL, asCopy: Bool = false) throws -> [LocalProject] {
        guard valid else { throw CocoaError(.fileWriteInvalidFileName) }
        var items = try LocalProject.read(file)
        guard let i = items.firstIndex(where: { $0.id == project }) else { throw CocoaError(.fileNoSuchFile) }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let original, !asCopy {
            guard let j = items[i].notes.firstIndex(where: { $0.id == original.id }),
                  items[i].notes[j].name.utf8.elementsEqual(original.name.utf8),
                  items[i].notes[j].content.utf8.elementsEqual(original.content.utf8) else { throw Conflict() }
            items[i].notes[j] = .init(id: original.id, name: title, content: content)
        } else {
            items[i].notes.insert(.init(name: title, content: content), at: 0)
        }
        try LocalProject.save(items, to: file)
        return items
    }
}

struct ProjectNoteEditor: View {
    @ViewState var edit: ProjectNoteEdit
    let file: URL
    let saved: ([LocalProject]) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var discard = false
    @ViewState private var conflict = false
    @ViewState private var failure = ""

    private func save() {
        do {
            saved(try edit.save(to: file, asCopy: conflict))
        } catch is ProjectNoteEdit.Conflict {
            conflict = true
            failure = text("This note changed or was deleted. Save your changes as a separate copy.",
                           "Заметку изменили или удалили. Сохраните правки отдельной копией.")
        } catch CocoaError.fileNoSuchFile {
            failure = text("Project deleted. Copy your text before closing.", "Проект удалён. Скопируйте текст перед закрытием.")
        } catch {
            failure = text("Could not save. Check free space and the 8 MiB library limit.",
                           "Не удалось сохранить. Проверьте место на диске и лимит библиотеки 8 МиБ.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(edit.original == nil ? text("New note", "Новая заметка") : text("Edit project copy", "Изменить копию в проекте"),
                  systemImage: "square.and.pencil").font(.headline)
            TextField(text("Note name", "Название заметки"), text: $edit.name)
            TextEditor(text: $edit.content).font(.body.monospaced()).border(.secondary.opacity(0.2))
            if !failure.isEmpty { Text(failure).foregroundStyle(.orange).font(.callout) }
            HStack {
                let bytes = edit.content.utf8.count
                Text(edit.name.count > 255 ? text("Name: up to 255 characters", "Название: до 255 символов") :
                     "\(bytes) / \(LocalDocument.maxInput) B")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(bytes > LocalDocument.maxInput || edit.name.count > 255 ? Color.orange : .secondary)
                Spacer()
                Button(text("Cancel", "Отмена")) {
                    if edit.changed { discard = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button(conflict ? text("Save a copy", "Сохранить копию") : text("Save", "Сохранить"), action: save)
                    .keyboardShortcut("s", modifiers: .command).buttonStyle(.borderedProminent)
                    .disabled(!edit.changed || !edit.valid)
            }
        }.padding(20).frame(width: 580, height: 420)
        .interactiveDismissDisabled(edit.changed)
        .alert(text("Discard changes?", "Отменить изменения?"), isPresented: $discard) {
            Button(text("Keep editing", "Продолжить редактирование"), role: .cancel) {}
            Button(text("Discard", "Не сохранять"), role: .destructive) { dismiss() }
        }
    }
}
