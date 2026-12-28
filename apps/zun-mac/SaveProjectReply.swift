import SwiftUI

struct SaveProjectReply: View {
    let reply: Message
    let file: URL
    let preferred: UUID?
    let saved: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var choices: [LocalProject] = []
    @ViewState private var selected: UUID?
    @ViewState private var name = ""
    @ViewState private var title = ""
    @ViewState private var loaded = false
    @ViewState private var error = ""

    private var valid: Bool {
        loaded && !ChatRecord.cleanTitle(name).isEmpty && name.count <= 90 &&
            (selected != nil || (!ChatRecord.cleanTitle(title).isEmpty && title.count <= 90))
    }

    private func save() {
        guard valid else { return }
        do {
            let id = try LocalProject.saveReply(reply, named: name, project: selected, newTitle: title, to: file)
            saved(id)
            dismiss()
        } catch CocoaError.fileNoSuchFile {
            error = text("Project no longer available. Reopen this dialog.", "Проект недоступен. Откройте окно заново.")
            loaded = false
        } catch {
            self.error = text("Could not save. Check disk space and the 8 MiB library limit.",
                              "Не удалось сохранить. Проверьте место на диске и лимит библиотеки 8 МиБ.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(text("Save reply to project", "Сохранить ответ в проект"), systemImage: "folder.badge.plus")
                .font(.headline)
            Text(verbatim: String(reply.content.prefix(240))).lineLimit(3).foregroundStyle(.secondary)
            if loaded {
                Picker(text("Project", "Проект"), selection: $selected) {
                    ForEach(choices) { project in
                        Text(verbatim: project.title).tag(Optional(project.id))
                    }
                    Text(text("New project…", "Новый проект…")).tag(nil as UUID?)
                }
                if selected == nil { TextField(text("Project name", "Название проекта"), text: $title) }
                TextField(text("Note name", "Название заметки"), text: $name)
                Text(text("Only the reply text is copied. The local Markdown note stays even if you delete the chat.",
                          "Сохранится только текст ответа. Локальная заметка Markdown останется даже после удаления чата."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(text("Cancel", "Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(text("Save", "Сохранить"), action: save).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(22).frame(width: 420)
        .onAppear {
            guard reply.content.utf8.count <= LocalDocument.maxInput,
                  !reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                error = text("Choose a nonempty reply up to 1 MiB.", "Выберите непустой ответ до 1 МиБ.")
                return
            }
            do {
                choices = try LocalProject.read(file)
                selected = choices.contains { $0.id == preferred } ? preferred : choices.first?.id
                name = text("Reply", "Ответ") + " · " + Date.now.formatted(date: .numeric, time: .shortened)
                loaded = true
            } catch {
                self.error = text("Could not open projects.", "Не удалось открыть проекты.")
            }
        }
    }
}
