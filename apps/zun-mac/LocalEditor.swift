import SwiftUI
import UniformTypeIdentifiers

// Kept outside Runtime: the editor is not part of browser state or chat history.
@MainActor final class LocalDocument: ObservableObject {
    nonisolated static let maxInput = 1 << 20
    @Published var content = "" {
        didSet { target = nil }
    }
    private struct Target {
        let range: NSRange
        let id: UUID
    }
    @Published private var target: Target?

    func fragment(_ range: NSRange) -> String? {
        guard range.length > 0, let bounds = Range(range, in: content) else { return nil }
        return String(content[bounds])
    }

    func attach(_ range: NSRange, to runtime: Runtime) -> Bool {
        let id = UUID()
        guard let value = fragment(range), runtime.insertExcerpt(value, canvas: id) else { return false }
        target = Target(range: range, id: id)
        if runtime.composerQuestion.isEmpty {
            runtime.composerQuestion = text("Revise this passage. Return only the replacement text.",
                                            "Отредактируй фрагмент. Верни только текст для замены.")
        }
        return true
    }

    struct Proposal {
        let before, after: String
        let reply: UUID
        fileprivate let range: NSRange
    }

    func proposal(in messages: [Message]) -> Proposal? {
        guard let target, messages.count >= 2,
              let reply = messages.last, reply.role == "assistant",
              let question = messages.dropLast().last, question.role == "user",
              let value = fragment(target.range),
              question.canvasID == target.id,
              !reply.content.isEmpty, !reply.content.utf8.elementsEqual(value.utf8),
              content.utf8.count <= Self.maxInput,
              content.utf8.count - value.utf8.count + reply.content.utf8.count <= Self.maxInput else { return nil }
        return Proposal(before: value, after: reply.content, reply: reply.id, range: target.range)
    }

    func rejectEdit() { target = nil }

    @discardableResult
    func accept(_ proposal: Proposal, in messages: [Message]) -> Bool {
        guard let active = self.proposal(in: messages), active.reply == proposal.reply,
              active.range == proposal.range, active.after.utf8.elementsEqual(proposal.after.utf8),
              let bounds = Range(active.range, in: content) else { return false }
        checkpoint()
        content.replaceSubrange(bounds, with: active.after)
        revision = UUID()
        return true
    }
    @Published var preview = false
    var supportsPreview: Bool {
        content.utf8.count <= Self.maxInput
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
    @Published private(set) var projectCopy = false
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
        replace(value, name: file?.lastPathComponent ?? "ZUN.md", projectCopy: false)
    }

    func openCopy(_ note: LocalProject.Note) -> Bool {
        guard note.content.utf8.count <= Self.maxInput, confirmDiscard() else { return false }
        replace(note.content, name: note.name, projectCopy: true)
        return true
    }

    private func replace(_ value: String, name: String, projectCopy: Bool) {
        preview = false
        versions.removeAll()
        content = value
        saved = value
        self.name = name
        self.projectCopy = projectCopy
        revision = UUID()
    }

    func export(to url: URL) throws {
        try Data(content.utf8).write(to: url, options: .atomic)
        name = url.lastPathComponent
        projectCopy = false
        saved = content
    }

    func confirmDiscard() -> Bool {
        guard changed || !versions.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = text("Discard unsaved changes?", "Удалить несохранённые изменения?")
        alert.informativeText = text("Your edits to \(name) are only in ZUN.", "Изменения в \(name) есть только в ZUN.")
        if !versions.isEmpty && !changed {
            alert.messageText = text("Discard Canvas versions?", "Удалить версии Canvas?")
            alert.informativeText = text("Only the temporary versions of \(name) will be lost.",
                                         "Будут удалены только временные версии \(name).")
        } else if !versions.isEmpty {
            alert.messageText = text("Discard Canvas versions and unsaved edits?", "Удалить версии Canvas и несохранённые правки?")
            alert.informativeText = text("Temporary versions of \(name) will be lost.", "Временные версии \(name) будут удалены.")
        }
        alert.addButton(withTitle: text("Cancel", "Отмена"))
        alert.addButton(withTitle: changed ? text("Discard edits", "Удалить правки") : text("Discard versions", "Удалить версии"))
        return alert.runModal() == .alertSecondButtonReturn
    }
}

struct CanvasDiff {
    enum Kind { case same, removed, added }
    struct Row {
        let kind: Kind
        let number: Int
        let value: String
    }
    let rows: [Row]
    let added, removed: Int

    // Keep line endings and Unicode normalization byte-exact. Bound the worst
    // case of CollectionDifference for unrelated documents.
    private static func lines(_ source: String) -> [Data]? {
        guard source.utf8.count <= 131072 else { return nil }
        var result: [Data] = []
        var start = source.startIndex
        for i in source.indices where source[i].isNewline {
            let end = source.index(after: i)
            result.append(Data(source[start..<end].utf8))
            guard result.count <= 1000 else { return nil }
            start = end
        }
        if start != source.endIndex { result.append(Data(source[start...].utf8)) }
        guard result.count <= 1000, result.allSatisfy({ $0.count <= 4096 }) else { return nil }
        return result
    }

    init?(_ previous: String, _ current: String, fragment: Bool = false) {
        guard let old = Self.lines(previous), let new = Self.lines(current) else { return nil }
        let changes = new.difference(from: old)
        let showEnd = !fragment || (previous.last?.isNewline == true) != (current.last?.isNewline == true)
        var deletes = Set<Int>(), inserts = Set<Int>()
        for change in changes {
            switch change {
            case .remove(let i, _, _): deletes.insert(i)
            case .insert(let i, _, _): inserts.insert(i)
            }
        }
        added = inserts.count
        removed = deletes.count
        var result: [Row] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            let kind: Kind, number: Int, bytes: Data
            if deletes.contains(i) {
                (kind, number, bytes) = (.removed, i + 1, old[i])
                i += 1
            } else if inserts.contains(j) {
                (kind, number, bytes) = (.added, j + 1, new[j])
                j += 1
            } else {
                (kind, number, bytes) = (.same, j + 1, new[j])
                i += 1
                j += 1
            }
            var value = String(decoding: bytes, as: UTF8.self)
            if let end = value.last, end.isNewline {
                value.removeLast()
                if end != "\n" { value += end == "\r\n" ? " ⟨CRLF⟩" : " ⟨\(end.debugDescription)⟩" }
            } else if kind != .same && showEnd { value += " ⟨EOF⟩" }
            result.append(Row(kind: kind, number: number, value: value))
        }
        rows = result
    }
}

private struct CanvasComparison: View {
    let version: LocalDocument.Version?
    let diff: CanvasDiff?
    let muted: Color
    let restore: () -> Void
    let close: () -> Void
    @ViewState private var changesOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(version.map { text("Since ", "С версии ") + $0.date.formatted(date: .omitted, time: .standard) }
                     ?? text("Selected text", "Выделенный текст"))
                    .font(.chat(14, weight: .semibold))
                Spacer()
                Button(version == nil ? text("Reject", "Отклонить") : text("Done", "Готово"), action: close)
                    .keyboardShortcut(.cancelAction)
                    #if ZUN_WORKSPACE_TEST
                    .background(CanvasProbe(target: .dismiss))
                    #endif
            }
            if let diff {
                HStack {
                    Text("+\(diff.added)  −\(diff.removed)").monospacedDigit()
                        .accessibilityLabel(text("Added: \(diff.added), removed: \(diff.removed)",
                                                 "Добавлено: \(diff.added), удалено: \(diff.removed)"))
                    Spacer()
                    Toggle(text("Changes only", "Только изменения"), isOn: $changesOnly)
                        #if ZUN_WORKSPACE_TEST
                        .background(CanvasProbe(target: .filter(changesOnly)))
                        #endif
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(diff.rows.indices, id: \.self) { i in
                            let row = diff.rows[i]
                            if !changesOnly || row.kind != .same {
                                HStack(alignment: .top, spacing: 6) {
                                    Text(String(row.number)).foregroundStyle(muted).frame(width: 34, alignment: .trailing)
                                    Text(row.kind == .added ? "+" : row.kind == .removed ? "−" : " ").bold()
                                    Text(verbatim: row.value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                }.font(.system(size: 13, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                                    .background(row.kind == .same ? Color.clear :
                                        (row.kind == .added ? Color.green : Color.red).opacity(0.13),
                                        in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                }
                Button(version == nil ? text("Accept replacement", "Принять замену") :
                       text("Restore this version", "Вернуть эту версию"), action: restore)
                    #if ZUN_WORKSPACE_TEST
                    .background(CanvasProbe(target: version == nil ? .accept : .restore))
                    #endif
            } else {
                Text(text("Compare up to 128 KiB, 1,000 lines and 4 KiB per line.",
                          "Сравнение доступно до 128 КиБ, 1000 строк и 4 КиБ на строку."))
                    .foregroundStyle(muted)
                Spacer()
            }
        }.font(.chat(13)).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if ZUN_WORKSPACE_TEST
// Measure the actual hit target without relying on popover chrome or screen scale.
struct CanvasProbe: NSViewRepresentable {
    enum Target: Equatable {
        case project(UUID), compare, filter(Bool), restore, attach, review, dismiss, accept
        case notation(raw: Bool), page(Int, of: Int), previousPage, nextPage, firstPage, lastPage
        case photoPreview, excerptPreview, closePhoto, closeExcerpt
    }
    let target: Target
    final class Marker: NSView {
        var target: Target?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        view.target = target
    }
}
#endif

struct LocalEditor: View {
    @ObservedObject var document: LocalDocument
    @ObservedObject var runtime: Runtime
    let projectFile: URL
    let inserted: () -> Void
    let selectionInserted: () -> Void
    let close: () -> Void
    @ViewState private var error = ""
    @FocusState private var editing: Bool
    @ViewState private var history = false
    private struct Comparison {
        let version: LocalDocument.Version
        let diff: CanvasDiff?
    }
    @ViewState private var comparison: Comparison?
    @ViewState private var selectedRange: NSRange?
    @ViewState private var replacement: LocalDocument.Proposal?
    @ViewState private var replacementDiff: CanvasDiff?

    private func compare(_ version: LocalDocument.Version) {
        history = false
        editing = false
        comparison = Comparison(version: version, diff: CanvasDiff(version.body, document.content))
    }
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
                    Button(text("Compare", "Сравнить")) { compare(version) }
                        .fixedSize().disabled(version.body.utf8.elementsEqual(document.content.utf8))
                    Button(text("Restore", "Вернуть")) {
                        document.restore(version)
                        history = false
                    }.fixedSize().disabled(document.content.utf8.count > LocalDocument.maxInput ||
                                          version.body.utf8.elementsEqual(document.content.utf8))
                }
            }
        }.font(.chat(13)).padding(16).frame(width: 392)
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

    private var reviewing: Bool { comparison != nil || replacement != nil }

    @ViewBuilder private var draftActions: some View {
        let selection = document.preview || reviewing ? nil : selectedRange
        let value = selection.flatMap(document.fragment) ?? document.content
        let large = value.utf8.count > runtime.remainingExcerptBytes
        let busy = runtime.asking || runtime.pendingQuestion != nil || runtime.dictating
        if !reviewing, let offer = document.proposal(in: runtime.messages) {
            Button(text("Review reply as replacement", "Проверить замену из ответа")) {
                editing = false
                replacementDiff = CanvasDiff(offer.before, offer.after, fragment: true)
                replacement = offer
            }.disabled(busy)
                #if ZUN_WORKSPACE_TEST
                .background(CanvasProbe(target: .review))
                #endif
        } else if replacement == nil {
            HStack {
                Text((selection == nil ? document.codeLanguage ?? "UTF-8" : text("Selection", "Выделено")) +
                     " · " + value.utf8.count.formatted() + text(" B", " Б"))
                    .font(.chat(12)).monospacedDigit().foregroundStyle(muted)
                Spacer()
                Button(selection == nil ? text("Add to draft", "В черновик") : text("Edit in chat", "Править в чате")) {
                    if let selection {
                        if document.attach(selection, to: runtime) {
                            selectedRange = nil
                            selectionInserted()
                        }
                    } else if runtime.insertExcerpt(document.content) { inserted(); close() }
                }.disabled(large || !value.contains { !$0.isWhitespace } || busy)
                    #if ZUN_WORKSPACE_TEST
                    .background(CanvasProbe(target: .attach))
                    #endif
            }
            Text(large ? DocumentExcerpts.limitHint(runtime.remainingExcerptBytes) :
                 text("Adding to the draft turns off web search. Send separately.",
                      "При вставке веб-поиск выключится. Отправка — отдельное действие."))
                .font(.chat(12)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 5) {
                Text("Canvas").font(.chat(16, weight: .semibold))
                Text(verbatim: document.name).font(.chat(13)).foregroundStyle(muted)
                    .lineLimit(1).truncationMode(.middle).help(document.name)
                if document.projectCopy {
                    Text(text("Copy", "Копия")).font(.chat(12)).foregroundStyle(muted).fixedSize()
                        .help(text("Editing here does not change the project document.",
                                   "Правки в Canvas не меняют документ в проекте."))
                }
                if document.changed {
                    Circle().fill(.primary).frame(width: 6, height: 6)
                        .accessibilityLabel(text("Unsaved", "Не сохранено"))
                }
                Spacer()
                tool("clock.arrow.circlepath", text("Versions", "Версии")) { history = true }
                    .popover(isPresented: $history) { versions }
                    .disabled(reviewing)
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
                                                    #if ZUN_WORKSPACE_TEST
                                                    .background(CanvasProbe(target: .project(project.id)))
                                                    #endif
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
            if reviewing {
                Text(replacement == nil ? text("Version comparison", "Сравнение версий") :
                     text("Proposed replacement", "Предложенная замена")).font(.chat(14, weight: .semibold))
                    .frame(height: 24).accessibilityAddTraits(.isHeader)
            } else {
                HStack {
                    Picker(text("Document view", "Вид документа"), selection: $document.preview) {
                        Text(text("Edit", "Текст")).tag(false)
                        Text(text("Preview", "Просмотр")).tag(true)
                    }.pickerStyle(.segmented).labelsHidden().disabled(!available)
                    Spacer()
                    if let latest = document.versions.first {
                        Button(text("Compare", "Сравнить")) { compare(latest) }
                            .disabled(latest.body.utf8.elementsEqual(document.content.utf8))
                            #if ZUN_WORKSPACE_TEST
                            .background(CanvasProbe(target: .compare))
                            #endif
                    }
                }
            }
            if !available && comparison == nil {
                Text(text("Preview supports documents up to 1 MiB.",
                          "Предпросмотр доступен для документов до 1 МиБ."))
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
                .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { event in
                    guard editing, !previewing, !reviewing, let view = event.object as? NSTextView,
                          !view.isFieldEditor, view.window?.firstResponder === view,
                          view.string.utf8.elementsEqual(document.content.utf8) else { return }
                    let range = view.selectedRange()
                    selectedRange = view.selectedRanges.count == 1 && range.length > 0 ? range : nil
                }
                .opacity(previewing || reviewing ? 0 : 1)
                .disabled(previewing || reviewing).accessibilityHidden(previewing || reviewing)
            if let offer = replacement {
                CanvasComparison(version: nil, diff: replacementDiff, muted: muted) {
                    if !document.accept(offer, in: runtime.messages) {
                        error = text("The reply changed. Review it again.", "Ответ изменился. Проверьте его заново.")
                    }
                    replacement = nil
                    replacementDiff = nil
                } close: {
                    document.rejectEdit()
                    replacement = nil
                    replacementDiff = nil
                }
            } else if let selection = comparison {
                CanvasComparison(version: selection.version, diff: selection.diff, muted: muted) {
                    document.restore(selection.version)
                    comparison = nil
                } close: {
                    comparison = nil
                    editing = !document.preview
                }.id(selection.version.id)
            } else if previewing {
                DocumentPreview(source: document.content, language: document.codeLanguage)
                    .id(document.codeLanguage)
            }
            }.padding(12)
                .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(editing ? muted : .clear).allowsHitTesting(false))
                .animation(reduced ? nil : .easeOut(duration: 0.14), value: editing)
                .onChange(of: available, initial: true) { if !available { document.preview = false } }
                .onChange(of: document.preview) { editing = !document.preview }
                .onChange(of: document.content) {
                    copied = ""; comparison = nil; selectedRange = nil; replacement = nil; replacementDiff = nil
                }
                .onChange(of: document.revision) { copied = ""; comparison = nil; selectedRange = nil; replacement = nil; replacementDiff = nil }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange) }
            else if !copied.isEmpty { Text(verbatim: copied).lineLimit(1).foregroundStyle(muted) }
            draftActions
        }.padding(16).onAppear { editing = !document.preview }
    }
}
