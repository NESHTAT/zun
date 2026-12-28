import SwiftUI
import UniformTypeIdentifiers

struct LocalProject: Identifiable, Codable {
    struct Note: Identifiable, Codable, Sendable {
        var id = UUID()
        let name, content: String
    }
    var id = UUID()
    var title: String
    var instructions = ""
    var notes: [Note] = []

    static func read(_ file: URL) throws -> [Self] {
        guard let data = try ChatStorage.privateData(file) else { return [] }
        let items = try JSONDecoder().decode([Self].self, from: data)
        try validate(items)
        return items
    }

    static func save(_ items: [Self], to file: URL) throws {
        try validate(items)
        try ChatStorage.writePrivate(JSONEncoder().encode(items), to: file)
    }

    static func saveReply(_ reply: Message, named name: String, project: UUID?, newTitle: String,
                          to file: URL) throws -> UUID {
        let label = ChatRecord.cleanTitle(name)
        guard reply.role == "assistant", !label.isEmpty, reply.content.utf8.count <= LocalDocument.maxInput,
              !reply.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        var items = try read(file)
        let index: Int
        if let project {
            guard let found = items.firstIndex(where: { $0.id == project }) else { throw CocoaError(.fileNoSuchFile) }
            index = found
        } else {
            let title = ChatRecord.cleanTitle(newTitle)
            guard !title.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
            items.insert(Self(title: title), at: 0)
            index = 0
        }
        let filename = label.lowercased().hasSuffix(".md") ? label : label + ".md"
        items[index].notes.insert(Note(name: filename, content: reply.content), at: 0)
        try save(items, to: file)
        return items[index].id
    }

    private static func validate(_ items: [Self]) throws {
        guard Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ project in
                  !project.title.isEmpty && project.title.count <= 90 &&
                  project.instructions.utf8.count <= DocumentExcerpts.draftLimit &&
                  Set(project.notes.map(\.id)).count == project.notes.count &&
                  project.notes.allSatisfy { $0.content.utf8.count <= LocalDocument.maxInput }
              }) else { throw CocoaError(.fileReadCorruptFile) }
    }
}

struct ProjectLibrary: View {
    enum Destination { case back, editor, chat(ChatRecord?) }
    let file: URL
    @ObservedObject var document: LocalDocument
    @ObservedObject var runtime: Runtime
    @Binding var selected: UUID?
    let finish: (Destination) -> Void
    @ViewState private var projects: [LocalProject] = []
    @ViewState private var editing: LocalProject?
    @ViewState private var reviewing: LocalProject?
    @ViewState private var noteEdit: ProjectNoteEdit?
    @ViewState private var query = ""
    @ViewState private var error = ""
    @ViewState private var loaded = false

    private var current: LocalProject? { projects.first { $0.id == selected } }

    @discardableResult private func commit(_ updated: [LocalProject]) -> Bool {
        guard loaded else { return false }
        do {
            try LocalProject.save(updated, to: file)
            projects = updated
            error = ""
            return true
        } catch {
            self.error = text("Could not save. Check disk space and the 8 MiB library limit.",
                              "Не удалось сохранить. Проверьте место на диске и лимит библиотеки 8 МиБ.")
            return false
        }
    }

    private func revise(_ change: (inout LocalProject) -> Void) {
        guard let index = projects.firstIndex(where: { $0.id == selected }) else { return }
        var copy = projects
        change(&copy[index])
        if commit(copy) { query = "" }
    }

    private func addFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["txt", "md", "csv", "swift", "rs", "py"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let content = try ChatStorage.readText(url, limit: LocalDocument.maxInput)
            revise { $0.notes.insert(.init(name: url.lastPathComponent, content: content), at: 0) }
        } catch {
            self.error = text("Select a nonempty UTF-8 text file up to 1 MiB.",
                              "Выберите непустой текстовый файл UTF-8 до 1 МиБ.")
        }
    }

    private func confirm(_ title: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text("Original files and chats will be kept.", "Исходные файлы и чаты сохранятся.")
        alert.addButton(withTitle: text("Cancel", "Отмена"))
        alert.addButton(withTitle: text("Delete", "Удалить"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                Button { finish(.back) } label: { Label(text("Back", "Назад"), systemImage: "chevron.left") }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Text(text("Projects", "Проекты")).font(.title2.bold())
                Button { editing = LocalProject(title: "") } label: {
                    Label(text("New project", "Новый проект"), systemImage: "plus.circle.fill")
                }.buttonStyle(.plain).disabled(!loaded)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(projects) { item in
                            Button { selected = item.id; query = "" } label: {
                                Label(item.title, systemImage: "folder").lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                                    .background(.primary.opacity(selected == item.id ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
                            }.buttonStyle(.plain)
                        }
                    }
                }
                Text(text("Project copies stay on this Mac, separately from chat history.",
                          "Копии документов хранятся на Mac отдельно от истории чатов."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(18).padding(.top, 25).frame(width: 210).background(.bar)
            VStack {
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                if let project = current {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack {
                                Text(project.title).font(.title.bold()).lineLimit(1)
                                Spacer()
                                Button(text("Edit", "Изменить")) { editing = project }
                                Button(role: .destructive) {
                                    guard confirm(text("Delete project and its copies?", "Удалить проект и его копии?")),
                                          commit(projects.filter { $0.id != project.id }) else { return }
                                    runtime.unlinkProject(project.id)
                                    selected = projects.first?.id
                                    query = ""
                                } label: { Image(systemName: "trash") }.accessibilityLabel(text("Delete project", "Удалить проект"))
                            }
                            if !project.instructions.isEmpty {
                                VStack(alignment: .leading, spacing: 9) {
                                    Text(text("Instructions", "Инструкции")).font(.headline)
                                    Text(verbatim: project.instructions).textSelection(.enabled)
                                    Button(text("Add to draft", "В черновик")) {
                                        if runtime.insertExcerpt(project.instructions) { finish(.chat(nil)) }
                                    }.disabled(runtime.asking || runtime.pendingQuestion != nil || runtime.dictating)
                                    Text(text("Turns off web search. Send separately.", "Веб-поиск выключится. Отправка вручную."))
                                        .foregroundStyle(.secondary).font(.caption)
                                }.tile()
                            }
                            documents(project)
                            chats(project)
                        }.padding(.horizontal, 4)
                    }.id(project.id)
                } else if loaded {
                    ContentUnavailableView(text("Create your first project", "Создайте первый проект"), systemImage: "folder.badge.plus",
                        description: Text(text("Keep instructions, documents and archived chats together.",
                                               "Соберите инструкции, документы и архивные чаты в одном месте.")))
                }
            }.padding(22).padding(.top, 18).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.onAppear {
            do {
                projects = try LocalProject.read(file)
                if !projects.contains(where: { $0.id == selected }) { selected = projects.first?.id }
                loaded = true
            } catch {
                self.error = text("Cannot open the library. Your file was not changed.", "Не удалось открыть библиотеку. Файл не изменён.")
            }
        }.sheet(item: $noteEdit) { edit in
            ProjectNoteEditor(edit: edit, file: file) { updated in
                projects = updated
                selected = edit.project
                query = ""
                error = ""
                noteEdit = nil
            }
        }.sheet(item: $reviewing) { project in
            DocumentReview(source: .project(project.notes), runtime: runtime, inserted: { finish(.chat(nil)) }, query: query)
        }.sheet(item: $editing) { initial in
            ProjectForm(item: initial) { item in
                var copy = projects
                if let index = copy.firstIndex(where: { $0.id == item.id }) { copy[index] = item }
                else { copy.insert(item, at: 0) }
                if commit(copy) { selected = item.id; query = ""; editing = nil; return true }
                return false
            }
        }
    }

    private func documents(_ project: LocalProject) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("Documents", "Документы"), systemImage: "doc.on.doc").font(.headline)
                Spacer()
                Button { noteEdit = ProjectNoteEdit(project: project.id) } label: {
                    Image(systemName: "square.and.pencil")
                }.help(text("New note", "Новая заметка")).accessibilityLabel(text("New note", "Новая заметка"))
                Button(text("Copy from editor", "Копия из редактора")) {
                    revise { $0.notes.insert(.init(name: document.name, content: document.content), at: 0) }
                }.disabled(document.content.isEmpty || document.content.utf8.count > LocalDocument.maxInput)
                Button(text("Copy file…", "Копия файла…"), action: addFile)
            }
            if !project.notes.isEmpty {
                HStack {
                    TextField(text("Search names and text", "Поиск по названию и тексту"), text: $query).textFieldStyle(.roundedBorder)
                    Button { reviewing = project } label: {
                        Label(text("Find passages", "Найти фрагменты"), systemImage: "doc.text.magnifyingglass")
                    }.keyboardShortcut("f", modifiers: [.command, .shift])
                }
            }
            ForEach(project.notes.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                $0.content.localizedCaseInsensitiveContains(query) }) { note in
                HStack {
                    Button { noteEdit = ProjectNoteEdit(project: project.id, original: note) } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: note.name).lineLimit(1)
                            Text(verbatim: String(note.content.prefix(110))).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(text("Edit project copy", "Изменить копию в проекте"))
                    Spacer()
                    Button(text("Append to editor", "Добавить в редактор")) {
                        document.append(note.content)
                        finish(.editor)
                    }
                    Button {
                        if confirm(text("Delete this copy?", "Удалить эту копию?")) {
                            revise { $0.notes.removeAll { $0.id == note.id } }
                        }
                    } label: { Image(systemName: "trash") }.accessibilityLabel(text("Delete copy", "Удалить копию"))
                }
            }
        }.tile()
    }

    private func chats(_ project: LocalProject) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("Chats", "Чаты"), systemImage: "bubble.left").font(.headline)
                Spacer()
                let ids = Set(projects.map(\.id))
                let available = runtime.history.filter { $0.projectID.map(ids.contains) != true }
                Menu(text("Link archive", "Из архива")) {
                    ForEach(available) { record in
                        Button(record.title) {
                            if let i = runtime.history.firstIndex(where: { $0.id == record.id }) { runtime.history[i].projectID = project.id }
                        }
                    }
                }.fixedSize().disabled(available.isEmpty)
            }
            if let first = runtime.messages.first?.id {
                let previous = runtime.activeProject
                let linked = previous == project.id
                let owner = projects.first { $0.id == previous }
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(text("Current chat", "Текущий чат"), systemImage: "bubble.left.fill")
                            .font(.caption).foregroundStyle(linked ? Color.orange : .secondary)
                        Button { finish(.chat(nil)) } label: {
                            Text(verbatim: runtime.activeTitle).lineLimit(1)
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    if !linked, let owner {
                        Button { selected = owner.id; query = "" } label: {
                            Label(owner.title, systemImage: "folder").lineLimit(1)
                        }.help(text("Open linked project", "Открыть связанный проект"))
                    } else {
                        Button(linked ? text("Unlink", "Отвязать") : text("Link current chat", "Привязать текущий чат")) {
                            runtime.linkActiveChat(first: first, from: previous, to: linked ? nil : project.id)
                        }.disabled(runtime.asking || runtime.pendingQuestion != nil || runtime.dictating || runtime.editing != nil)
                    }
                }
            }
            if !runtime.storesHistory {
                Text(text("Chat links last until quit while history is off.", "История выключена. Привязки чатов действуют до выхода."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).font(.caption).foregroundStyle(.orange) }
            ForEach(runtime.history.filter { $0.projectID == project.id }) { record in
                HStack {
                    Button(record.title) { finish(.chat(record)) }.buttonStyle(.plain).lineLimit(1)
                    Spacer()
                    Button(text("Unlink", "Отвязать")) {
                        if let i = runtime.history.firstIndex(where: { $0.id == record.id }) { runtime.history[i].projectID = nil }
                    }
                }
            }
        }.tile()
    }
}

private struct ProjectForm: View {
    @ViewState var item: LocalProject
    let save: (LocalProject) -> Bool
    @Environment(\.dismiss) private var dismiss
    @ViewState private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField(text("Project name", "Название проекта"), text: $item.title)
            Text(text("Instructions · optional", "Инструкции · необязательно")).font(.headline)
            TextEditor(text: $item.instructions).frame(height: 130)
            Text("\(item.instructions.utf8.count) / \(DocumentExcerpts.draftLimit) B").font(.caption)
            if failed { Text(text("Could not save. Check free space and the 8 MiB limit.", "Не удалось сохранить. Проверьте место и лимит 8 МиБ.")).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button(text("Cancel", "Отмена")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(text("Save", "Сохранить")) {
                    item.title = ChatRecord.cleanTitle(item.title)
                    item.instructions = item.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                    failed = !save(item)
                }.keyboardShortcut(.defaultAction)
                    .disabled(ChatRecord.cleanTitle(item.title).isEmpty || item.title.count > 90 ||
                              item.instructions.utf8.count > DocumentExcerpts.draftLimit)
            }
        }.padding(22).frame(width: 430)
    }
}
