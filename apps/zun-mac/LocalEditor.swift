import SwiftUI
import UniformTypeIdentifiers

// Kept outside Runtime: the editor is not part of browser state or chat history.
@MainActor final class LocalDocument: ObservableObject {
    nonisolated static let maxInput = 1 << 20
    @Published var content = ""
    @Published var preview = false
    var supportsPreview: Bool {
        content.utf8.count <= 32768 && (codeLanguage != nil || content.lazy.filter { $0.isNewline }.prefix(256).count < 256)
    }
    var codeLanguage: String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "swift": "Swift"
        case "rs": "Rust"
        case "py": "Python"
        default: nil
        }
    }
    @Published private(set) var name = "ZUN.md"
    @Published private var saved = ""
    @Published private(set) var revision = UUID()
    var changed: Bool { !content.utf8.elementsEqual(saved.utf8) }
    struct Version: Identifiable {
        let id = UUID()
        let date = Date()
        let body: String
    }
    @Published private(set) var versions: [Version] = []
    var canCheckpoint: Bool {
        content.utf8.count <= Self.maxInput && versions.first?.body.utf8.elementsEqual(content.utf8) != true
    }

    func checkpoint() {
        guard canCheckpoint else { return }
        versions.insert(Version(body: content), at: 0)
        if versions.count > 8 { versions.removeLast() }
    }

    func restore(_ version: Version) {
        guard content.utf8.count <= Self.maxInput, versions.contains(where: { $0.id == version.id }),
              !content.utf8.elementsEqual(version.body.utf8) else { return }
        checkpoint()
        content = version.body
        revision = UUID()
    }

    func append(_ reply: String) {
        guard !reply.isEmpty else { return }
        content += (content.isEmpty ? "" : "\n\n") + reply
    }

    func load(_ file: URL?) throws {
        let value = try file.map { try ChatStorage.readText($0, limit: Self.maxInput, allowEmpty: true) } ?? ""
        preview = false
        versions.removeAll()
        content = value
        saved = value
        name = file?.lastPathComponent ?? "ZUN.md"
        revision = UUID()
    }

    func export(to url: URL) throws {
        try Data(content.utf8).write(to: url, options: .atomic)
        name = url.lastPathComponent
        saved = content
    }

    func confirmDiscard() -> Bool {
        guard changed || !versions.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = text("Discard unsaved changes?", "Удалить несохранённые изменения?")
        alert.informativeText = text("Your edits to \(name) are only in ZUN.", "Изменения в \(name) есть только в ZUN.")
        if !versions.isEmpty {
            alert.messageText = text("Discard Canvas versions and unsaved edits?", "Удалить версии Canvas и несохранённые правки?")
            alert.informativeText = text("Temporary versions of \(name) will be lost.", "Временные версии \(name) будут удалены.")
        }
        alert.addButton(withTitle: text("Cancel", "Отмена"))
        alert.addButton(withTitle: text("Discard", "Удалить изменения"))
        return alert.runModal() == .alertSecondButtonReturn
    }
}

struct LocalEditor: View {
    @ObservedObject var document: LocalDocument
    @ObservedObject var runtime: Runtime
    let projectFile: URL
    let inserted: () -> Void
    let close: () -> Void
    @ViewState private var error = ""
    @FocusState private var editing: Bool
    @ViewState private var history = false
    private struct ProjectChoices: Identifiable {
        let id = UUID()
        let projects: [LocalProject]
    }
    @ViewState private var choices: ProjectChoices?
    @ViewState private var copied = ""
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    private var muted: Color { Color(white: scheme == .dark ? 0.68 : 0.36) }

    private func copyToProject(_ project: LocalProject) {
        var edit = ProjectNoteEdit(project: project.id)
        edit.name = document.name
        edit.content = document.content
        do {
            _ = try edit.save(to: projectFile)
            copied = text("Copy saved in ", "Копия сохранена в ") + project.title
            error = ""
        } catch {
            self.error = text("Could not save a project copy.", "Не удалось сохранить копию в проект.")
        }
        choices = nil
    }

    private var versions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(text("Canvas versions", "Версии Canvas")).font(.chat(16, weight: .semibold))
            Text(text("Last 8 snapshots, in memory until you change documents or quit.",
                      "Последние 8 версий хранятся в памяти до смены документа или выхода."))
                .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            Button(text("Save version", "Сохранить версию")) { document.checkpoint() }
                .disabled(!document.canCheckpoint)
            if document.content.utf8.count > LocalDocument.maxInput {
                Text(text("Versions require a document up to 1 MiB.", "Версии доступны для документов до 1 МиБ."))
            }
            ForEach(document.versions) { version in
                HStack {
                    VStack(alignment: .leading) {
                        Text(version.date.formatted(date: .omitted, time: .standard) + " · \(version.body.utf8.count) B")
                            .font(.chat(12, weight: .medium))
                        Text(verbatim: version.body.isEmpty ? text("Empty", "Пусто") : String(version.body.prefix(80)))
                            .lineLimit(1).foregroundStyle(muted)
                    }
                    Spacer()
                    Button(text("Restore", "Вернуть")) {
                        document.restore(version)
                        history = false
                    }.fixedSize().disabled(document.content.utf8.count > LocalDocument.maxInput ||
                                          version.body.utf8.elementsEqual(document.content.utf8))
                }
            }
        }.font(.chat(13)).padding(16).frame(width: 336)
    }

    private func tool(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 30, height: 30).contentShape(Rectangle()) }
            .buttonStyle(ChatIconStyle(compact: true)).help(label).accessibilityLabel(label)
    }

    private func open(_ file: URL?) {
        guard document.confirmDiscard() else { return }
        do {
            try document.load(file)
            error = ""
            editing = true
        } catch {
            self.error = text("Choose a local UTF-8 file up to 1 MiB: TXT, MD, CSV, Swift, Rust or Python.",
                              "Нужен локальный файл UTF-8 до 1 МиБ: TXT, MD, CSV, Swift, Rust или Python.")
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try document.export(to: url)
            error = ""
        } catch {
            self.error = text("Could not save. Choose another location.", "Не удалось сохранить. Выберите другую папку.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 5) {
                Text("Canvas").font(.chat(16, weight: .semibold))
                Text(verbatim: document.name).font(.chat(13)).foregroundStyle(muted)
                    .lineLimit(1).truncationMode(.middle).help(document.name)
                if document.changed {
                    Circle().fill(.primary).frame(width: 6, height: 6)
                        .accessibilityLabel(text("Unsaved", "Не сохранено"))
                }
                Spacer()
                tool("clock.arrow.circlepath", text("Versions", "Версии")) { history = true }
                    .popover(isPresented: $history) { versions }
                tool("folder.badge.plus", text("Save copy to project", "Сохранить копию в проект")) {
                    do {
                        choices = ProjectChoices(projects: try LocalProject.read(projectFile))
                    } catch { self.error = text("Could not open projects.", "Не удалось открыть проекты.") }
                }.disabled(document.content.utf8.count > LocalDocument.maxInput || !document.content.contains { !$0.isWhitespace })
                    .popover(item: $choices) { selection in
                        let projects = selection.projects
                        VStack(alignment: .leading, spacing: 10) {
                            Text(text("Save a copy", "Сохранить копию")).font(.chat(15, weight: .semibold))
                            if projects.isEmpty {
                                Text(text("Create a project in Projects first.", "Сначала создайте проект в разделе «Проекты»."))
                            } else {
                                ScrollView {
                                    LazyVStack(alignment: .leading) {
                                        ForEach(projects) { project in
                                            Button { copyToProject(project) } label: {
                                                Label(project.title, systemImage: "folder").lineLimit(1)
                                                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                                    .contentShape(Rectangle())
                                            }.buttonStyle(ChatIconStyle(compact: true))
                                        }
                                    }
                                }.frame(height: min(240, CGFloat(projects.count) * 42))
                            }
                        }.padding(16).frame(width: 280)
                    }
                Menu {
                    Button(text("New", "Новый")) { open(nil) }
                    Button(text("Open…", "Открыть…")) {
                        let picker = NSOpenPanel()
                        picker.allowedContentTypes = ["txt", "md", "csv", "swift", "rs", "py"].compactMap { UTType(filenameExtension: $0) }
                        if picker.runModal() == .OK, let file = picker.url { open(file) }
                    }
                    Button(text("Save as…", "Сохранить как…"), action: save).keyboardShortcut("s")
                } label: { Image(systemName: "ellipsis").frame(width: 30, height: 30) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(text("File actions", "Действия с файлом"))
                tool("xmark", text("Hide Canvas", "Скрыть Canvas"), action: close)
            }
            let available = document.supportsPreview
            let previewing = available && document.preview
            Picker(text("Document view", "Вид документа"), selection: $document.preview) {
                Text(text("Edit", "Текст")).tag(false)
                Text(text("Preview", "Просмотр")).tag(true)
            }.pickerStyle(.segmented).labelsHidden().disabled(!available)
                .onChange(of: available, initial: true) { if !available { document.preview = false } }
            if !available {
                Text(text("Preview supports 32 KiB and up to 256 Markdown lines.",
                          "Предпросмотр доступен до 32 КиБ и 256 строк Markdown."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            // Keep the native editor alive to retain its selection and undo stack.
            ZStack(alignment: .topLeading) {
            TextEditor(text: $document.content)
                .font(.system(size: 14, design: .monospaced)).scrollContentBackground(.hidden)
                .focused($editing).id(document.revision)
                .accessibilityLabel(text("Document", "Документ"))
                .overlay(alignment: .topLeading) {
                    if document.content.isEmpty {
                        Text(text("Write here or add a reply from chat.", "Начните писать или добавьте ответ из чата."))
                            .foregroundStyle(.secondary).padding(.leading, 5).allowsHitTesting(false)
                    }
                }
                .opacity(previewing ? 0 : 1)
                .disabled(previewing).accessibilityHidden(previewing)
            if previewing {
                ScrollView {
                    if document.content.isEmpty {
                        Text(text("Nothing to preview yet.", "Пока нет текста для просмотра."))
                            .foregroundStyle(.secondary)
                    } else {
                        ChatMarkup(source: document.content, codeLanguage: document.codeLanguage)
                            .font(.chat(15)).lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            }.padding(12)
                .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(editing ? muted : .clear).allowsHitTesting(false))
                .animation(reduced ? nil : .easeOut(duration: 0.14), value: editing)
                .onChange(of: document.preview) { editing = !document.preview }
                .onChange(of: document.content) { copied = "" }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange) }
            else if !copied.isEmpty { Text(verbatim: copied).lineLimit(1).foregroundStyle(muted) }
            let bytes = document.content.utf8.count
            let large = bytes > DocumentExcerpts.draftLimit
            HStack {
                Text((document.codeLanguage ?? "UTF-8") + " · " + bytes.formatted() + text(" B", " Б"))
                    .font(.chat(12)).monospacedDigit().foregroundStyle(muted)
                Spacer()
                Button(text("Add to draft", "В черновик")) {
                    if runtime.insertExcerpt(document.content) { inserted(); close() }
                }.disabled(large || document.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           runtime.asking || runtime.pendingQuestion != nil || runtime.dictating)
            }
            Text(large ? text("Shorten to 8 KiB to add to chat.", "Для вставки в чат сократите текст до 8 КиБ.") :
                 text("Adding to the draft turns off web search. Send separately.",
                      "При вставке веб-поиск выключится. Отправка — отдельное действие."))
                .font(.chat(12)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
        }.padding(16).onAppear { editing = !document.preview }
    }
}
