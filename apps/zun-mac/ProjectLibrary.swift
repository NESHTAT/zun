import SwiftUI
import UniformTypeIdentifiers

struct LocalProject: Identifiable, Codable {
    struct Note: Identifiable, Codable, Sendable {
        var id = UUID()
        let name, content: String

        func preview(matching term: String) -> String? {
            if term.isEmpty || name.localizedCaseInsensitiveContains(term) {
                return String(content.prefix(110))
            }
            guard let match = content.localizedStandardRange(of: term) else { return nil }
            let prefix = content[..<match.lowerBound].suffix(32)
            let context = prefix.lastIndex(where: \.isNewline).map { prefix[prefix.index(after: $0)...] } ?? prefix
            let tail = content[match.lowerBound...].prefix(110).prefix(while: { !$0.isNewline })
            return (context.startIndex == content.startIndex ? "" : "…") + String(context) + String(tail)
        }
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

struct ChatProjectChoice: Identifiable, Sendable {
    let id: UUID
    let title: String

    static func load(_ file: URL) async throws -> [Self] {
        try LocalProject.read(file).map { Self(id: $0.id, title: $0.title) }
    }
}

struct ChatProjectPicker: View {
    let file: URL
    let selection: UUID?
    let choose: (ChatProjectChoice?) -> Void
    @ViewState private var choices: [ChatProjectChoice]?
    @ViewState private var failed = false

    private func option(_ project: ChatProjectChoice?) -> some View {
        let selected = project?.id == selection
        let title = project?.title ?? text("All chats", "Все чаты")
        return Button { choose(project) } label: {
            HStack(spacing: 9) {
                Image(systemName: project == nil ? "bubble.left.and.bubble.right" : "folder")
                    .frame(width: 17)
                Text(verbatim: title).lineLimit(1)
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark") }
            }.font(.chat(13)).padding(.horizontal, 10).frame(height: 32).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true)).help(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            option(nil)
            Divider()
            if let choices, !choices.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(choices) { option($0) }
                    }
                }.frame(height: CGFloat(min(choices.count, 8)) * 32)
            } else if failed || choices != nil {
                Text(failed ? text("Could not read projects", "Не удалось прочитать проекты") :
                        text("No projects yet", "Проектов пока нет"))
                    .font(.chat(13)).padding(10)
            } else {
                ProgressView().controlSize(.small).padding(10)
            }
        }.padding(8).frame(width: 240)
            .task(id: file) {
                do { choices = try await ChatProjectChoice.load(file) }
                catch { failed = true }
            }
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
    private struct Review: Identifiable {
        let id = UUID()
        let notes: [LocalProject.Note]
    }
    @ViewState private var reviewing: Review?
    @ViewState private var noteEdit: ProjectNoteEdit?
    @ViewState private var query = ""
    @ViewState private var error = ""
    @ViewState private var loaded = false
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var muted: Color { Color(white: scheme == .dark ? 0.68 : 0.36) }
    private var filter: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var locked: Bool { runtime.asking || runtime.pendingQuestion != nil || runtime.dictating }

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
            VStack(alignment: .leading, spacing: 10) {
                Button { finish(.back) } label: {
                    Label(text("Back", "Назад"), systemImage: "chevron.left").padding(.horizontal, 9).frame(height: 32)
                }.buttonStyle(ChatIconStyle(compact: true)).keyboardShortcut(.cancelAction)
                Text(text("Projects", "Проекты")).font(.chat(19, weight: .semibold)).padding(.horizontal, 9)
                Button { editing = LocalProject(title: "") } label: {
                    Label(text("New project", "Новый проект"), systemImage: "plus")
                        .padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .contentShape(Rectangle())
                }.buttonStyle(ChatIconStyle(compact: true)).disabled(!loaded)
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(projects) { item in
                            Button {
                                selected = item.id
                                query = ""
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: selected == item.id ? "folder.fill" : "folder")
                                    Text(verbatim: item.title).lineLimit(1)
                                    Spacer(minLength: 0)
                                    Text("\(item.notes.count)").font(.chat(12)).foregroundStyle(muted)
                                        .accessibilityLabel(text("Documents: ", "Документы: ") + "\(item.notes.count)")
                                }.padding(.horizontal, 9).frame(height: 35)
                                    .background(.primary.opacity(selected == item.id ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
                                    .contentShape(Rectangle())
                            }.buttonStyle(ChatIconStyle(compact: true)).help(item.title)
                                .accessibilityAddTraits(selected == item.id ? .isSelected : [])
                        }
                    }.animation(reduced ? nil : .easeOut(duration: 0.14), value: selected)
                }
                Text(text("Project copies stay on this Mac, separately from chat history.",
                          "Копии документов хранятся на Mac отдельно от истории чатов."))
                    .font(.chat(12)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true).padding(9)
            }.font(.chat(13)).padding(12).padding(.top, 23).frame(width: 218)
                .background(Color(white: scheme == .dark ? 0.063 : 0.957))
            VStack {
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                if let project = current {
                    header(project)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            if !project.instructions.isEmpty && filter.isEmpty {
                                let tooLarge = project.instructions.utf8.count > runtime.remainingExcerptBytes
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(text("Instructions", "Инструкции")).font(.chat(15, weight: .semibold))
                                        Spacer()
                                        Button(text("Add to draft", "В черновик")) {
                                            if runtime.insertExcerpt(project.instructions) { finish(.chat(nil)) }
                                        }.buttonStyle(.borderless).disabled(locked || tooLarge)
                                    }
                                    Text(verbatim: project.instructions).textSelection(.enabled).lineSpacing(3)
                                    Text(tooLarge ? DocumentExcerpts.limitHint(runtime.remainingExcerptBytes) :
                                         text("Adding to a draft disables web search. Send manually.",
                                              "При вставке веб-поиск выключится. Отправка вручную."))
                                        .foregroundStyle(muted).font(.chat(12))
                                }
                            }
                            documents(project)
                            chats(project)
                        }.padding(.vertical, 10).padding(.horizontal, 4)
                    }.id(project.id).scrollBounceBehavior(.basedOnSize)
                } else if loaded {
                    ContentUnavailableView(text("Create your first project", "Создайте первый проект"), systemImage: "folder.badge.plus",
                        description: Text(text("Keep instructions, documents and archived chats together.",
                                               "Соберите инструкции, документы и архивные чаты в одном месте.")))
                }
            }.font(.chat(13)).frame(maxWidth: 780).padding(.horizontal, 25).padding(.top, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        }.sheet(item: $reviewing) { review in
            DocumentReview(source: .project(review.notes), runtime: runtime, inserted: { finish(.chat(nil)) }, query: filter)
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

    private func header(_ project: LocalProject) -> some View {
        VStack(spacing: 13) {
            HStack {
                Text(verbatim: project.title).font(.chat(24, weight: .semibold)).tracking(-0.5)
                    .lineLimit(1).help(project.title).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { noteEdit = ProjectNoteEdit(project: project.id) } label: {
                    Label(text("New note", "Новая заметка"), systemImage: "square.and.pencil")
                        .padding(.horizontal, 11).frame(height: 32).background(.primary.opacity(0.08), in: Capsule())
                }.buttonStyle(.plain).fixedSize()
                Menu {
                    Button(text("Copy file…", "Копия файла…"), systemImage: "doc.badge.plus", action: addFile)
                    Button(text("Copy from editor", "Копия из редактора"), systemImage: "doc.on.doc") {
                        revise { $0.notes.insert(.init(name: document.name, content: document.content), at: 0) }
                    }.disabled(document.content.isEmpty || document.content.utf8.count > LocalDocument.maxInput)
                    Divider()
                    Button(text("Edit project", "Изменить проект"), systemImage: "pencil") { editing = project }
                    Button(role: .destructive) {
                        guard confirm(text("Delete project and its copies?", "Удалить проект и его копии?")),
                              commit(projects.filter { $0.id != project.id }) else { return }
                        runtime.unlinkProject(project.id)
                        selected = projects.first?.id
                        query = ""
                    } label: { Label(text("Delete project", "Удалить проект"), systemImage: "trash") }
                } label: { Image(systemName: "ellipsis").frame(width: 30, height: 32) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(text("Project actions", "Действия проекта"))
            }
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(muted)
                TextField(text("Search documents and chats", "Поиск по документам и чатам"), text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { if query.isEmpty { searching = false } else { query = "" } }
                if !query.isEmpty {
                    Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(text("Clear search", "Сбросить поиск"))
                }
            }.padding(.horizontal, 12).frame(height: 36)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(searching ? muted : .clear).allowsHitTesting(false))
        }.padding(.horizontal, 4)
    }

    private func documents(_ project: LocalProject) -> some View {
        let term = filter
        let notes = project.notes.compactMap { note in
            note.preview(matching: term).map { (note: note, preview: $0) }
        }
        return LazyVStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(text("Documents", "Документы")).font(.chat(15, weight: .semibold))
                Text("\(notes.count)").foregroundStyle(muted).monospacedDigit()
                Spacer()
                if !project.notes.isEmpty {
                    Button { reviewing = Review(notes: project.notes) } label: {
                        Label(text("Find passages", "Найти фрагменты"), systemImage: "doc.text.magnifyingglass")
                    }.buttonStyle(.borderless).keyboardShortcut("f", modifiers: [.command, .shift])
                }
            }
            if notes.isEmpty {
                if term.isEmpty {
                    Button(text("Add a copy of a file…", "Добавить копию файла…"), action: addFile).buttonStyle(.borderless)
                } else {
                    Text(text("No matching documents", "Документы не найдены")).foregroundStyle(muted)
                }
            }
            ForEach(notes, id: \.note.id) { result in
                let note = result.note
                HStack(spacing: 10) {
                    Button { noteEdit = ProjectNoteEdit(project: project.id, original: note) } label: {
                        HStack(spacing: 11) {
                            Image(systemName: "doc.text").font(.system(size: 17)).foregroundStyle(muted)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: note.name).font(.chat(14, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: result.preview).lineLimit(1).font(.chat(12)).foregroundStyle(muted)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 7).padding(.horizontal, 6)
                            .contentShape(Rectangle())
                    }.buttonStyle(ChatIconStyle(compact: true)).help(text("Edit project copy", "Изменить копию в проекте"))
                    Button {
                        if document.openCopy(note) { finish(.editor) }
                    } label: {
                        Text("Canvas").font(.chat(12, weight: .medium)).fixedSize()
                            .padding(.horizontal, 6).frame(height: 30).contentShape(Rectangle())
                    }.buttonStyle(ChatIconStyle(compact: true))
                        .help(text("Open a copy in Canvas", "Открыть копию в Canvas"))
                        .accessibilityLabel(text("Open a copy in Canvas: ", "Открыть копию в Canvas: ") + note.name)
                    let short = note.content.utf8.count <= runtime.remainingExcerptBytes
                    Button {
                        if !short { reviewing = Review(notes: [note]) }
                        else if runtime.insertExcerpt(note.content) { finish(.chat(nil)) }
                    } label: {
                        Image(systemName: "paperclip").frame(width: 30, height: 30)
                    }.buttonStyle(ChatIconStyle(compact: true)).disabled(locked || !note.content.contains { !$0.isWhitespace })
                        .help(short ? text("Add to draft", "В черновик") : text("Select passages", "Выбрать фрагменты"))
                        .accessibilityLabel(short ? text("Add to draft", "В черновик") : text("Select passages", "Выбрать фрагменты"))
                    Menu {
                        Button(text("Append to Canvas", "Добавить в конец Canvas"), systemImage: "square.and.pencil") {
                            document.append(note.content)
                            finish(.editor)
                        }
                        Button(role: .destructive) {
                            if confirm(text("Delete this copy?", "Удалить эту копию?")) {
                                revise { $0.notes.removeAll { $0.id == note.id } }
                            }
                        } label: { Label(text("Delete copy", "Удалить копию"), systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis").frame(width: 28, height: 30) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel(text("Document actions: ", "Действия документа: ") + note.name)
                }
            }
        }
    }

    private func chats(_ project: LocalProject) -> some View {
        let term = filter
        let matches = runtime.history.filter { $0.projectID == project.id && $0.matches(term) }
        let showActive = !runtime.messages.isEmpty && (term.isEmpty || (runtime.activeProject == project.id &&
            (runtime.activeTitle.localizedCaseInsensitiveContains(term) ||
             runtime.messages.contains { $0.content.localizedCaseInsensitiveContains(term) })))
        return LazyVStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(text("Chats", "Чаты")).font(.chat(15, weight: .semibold))
                Text("\(matches.count + (showActive && runtime.activeProject == project.id ? 1 : 0))").foregroundStyle(muted)
                Spacer()
                let ids = Set(projects.map(\.id))
                let available = runtime.history.filter { $0.projectID.map(ids.contains) != true }
                Menu(text("Link archive", "Из архива")) {
                    ForEach(available) { record in
                        Button(record.title) {
                            if let i = runtime.history.firstIndex(where: { $0.id == record.id }) { runtime.history[i].projectID = project.id }
                        }
                    }
                }.menuStyle(.borderlessButton).fixedSize().disabled(available.isEmpty)
            }
            if !term.isEmpty && matches.isEmpty && !showActive {
                Text(text("No matching chats", "Чаты не найдены")).foregroundStyle(muted)
            }
            if showActive, let first = runtime.messages.first?.id {
                let previous = runtime.activeProject
                let linked = previous == project.id
                let owner = projects.first { $0.id == previous }
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(text("Current chat", "Текущий чат"), systemImage: "bubble.left.fill")
                            .font(.chat(12)).foregroundStyle(muted)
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
            ForEach(matches) { record in
                HStack {
                    Button { finish(.chat(record)) } label: {
                        Label(record.title, systemImage: "bubble.left").lineLimit(1)
                    }.buttonStyle(.plain)
                    Spacer()
                    Button(text("Unlink", "Отвязать")) {
                        if let i = runtime.history.firstIndex(where: { $0.id == record.id }) { runtime.history[i].projectID = nil }
                    }
                }
            }
            if !runtime.storesHistory {
                Text(text("Chat links last until quit while history is off.", "История выключена. Привязки чатов действуют до выхода."))
                    .font(.chat(12)).foregroundStyle(muted)
            }
            if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).font(.caption).foregroundStyle(.orange) }
        }.buttonStyle(.borderless)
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
