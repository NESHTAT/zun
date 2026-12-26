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

    func append(_ reply: String) {
        guard !reply.isEmpty else { return }
        content += (content.isEmpty ? "" : "\n\n") + reply
    }

    func load(_ file: URL?) throws {
        let value = try file.map { try ChatStorage.readText($0, limit: Self.maxInput, allowEmpty: true) } ?? ""
        preview = false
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
        guard changed else { return true }
        let alert = NSAlert()
        alert.messageText = text("Discard unsaved changes?", "Удалить несохранённые изменения?")
        alert.informativeText = text("Your edits to \(name) are only in ZUN.", "Изменения в \(name) есть только в ZUN.")
        alert.addButton(withTitle: text("Cancel", "Отмена"))
        alert.addButton(withTitle: text("Discard", "Удалить изменения"))
        return alert.runModal() == .alertSecondButtonReturn
    }
}

struct LocalEditor: View {
    @ObservedObject var document: LocalDocument
    @ObservedObject var runtime: Runtime
    let inserted: () -> Void
    let close: () -> Void
    @ViewState private var error = ""
    @FocusState private var editing: Bool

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
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(.orange)
                Text(document.name).font(.headline).lineLimit(1).truncationMode(.middle)
                if document.changed {
                    Circle().fill(.orange).frame(width: 7, height: 7)
                        .accessibilityLabel(text("Unsaved", "Не сохранено"))
                }
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).accessibilityLabel(text("Hide editor", "Скрыть редактор"))
            }
            HStack {
                Button(text("New", "Новый")) { open(nil) }
                Button(text("Open…", "Открыть…")) {
                    let picker = NSOpenPanel()
                    picker.allowedContentTypes = ["txt", "md", "csv", "swift", "rs", "py"].compactMap { UTType(filenameExtension: $0) }
                    if picker.runModal() == .OK, let file = picker.url { open(file) }
                }
                Spacer()
                Button(text("Save as…", "Сохранить как…"), action: save).keyboardShortcut("s")
            }.controlSize(.small)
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
            }.onChange(of: document.preview) { editing = !document.preview }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.orange) }
            Divider()
            let bytes = document.content.utf8.count
            let large = bytes > DocumentExcerpts.draftLimit
            HStack {
                Text(bytes.formatted() + text(" B", " Б"))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button(text("Add to draft", "В черновик")) {
                    if runtime.insertExcerpt(document.content) { inserted(); close() }
                }.disabled(large || document.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           runtime.asking || runtime.pendingQuestion != nil)
            }
            Text(large ? text("Shorten to 8 KiB to add to chat.", "Для вставки в чат сократите текст до 8 КиБ.") :
                 text("Adding to the draft turns off web search. Send separately.",
                      "При вставке веб-поиск выключится. Отправка — отдельное действие."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(16).onAppear { editing = !document.preview }
    }
}
