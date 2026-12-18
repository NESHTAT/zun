import SwiftUI

struct Persona: Codable, Identifiable {
    let id: UUID
    let name, instruction: String
    let limit: Int
    let thinking: Bool
}

struct ModelLibrary: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ViewState private var editing: UUID?
    @ViewState private var name = ""
    @ViewState private var instruction = ""
    @ViewState private var limit = 32
    @ViewState private var thinking = false
    @ViewState private var profiles = false
    private var locked: Bool { runtime.child != nil || runtime.asking }
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        !title.isEmpty && title.count <= 40 && instruction.count <= 160 &&
        !instruction.contains(where: \.isNewline) &&
        !runtime.personas.contains { $0.id != editing && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("ZUN", systemImage: "cube").font(.headline)
                Spacer()
                Picker("", selection: $profiles) {
                    Text(text("Models", "Модели")).tag(false)
                    Text(text("My profiles", "Мои профили")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 235)
                Spacer()
                Button(text("Done", "Готово")) { catalog.libraryOpen = false }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if profiles { editor } else { models }
            Spacer(minLength: 0)
            if locked {
                Text(text("End the session to make changes.", "Для изменений завершите сессию."))
                    .foregroundStyle(.secondary)
            }
        }.padding(24).frame(width: 540, height: 430).tint(.orange)
        .onAppear { edit(runtime.persona) }
    }

    private var models: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(text("On this Mac", "На этом Mac")).font(.title2.bold())
            ForEach([Runtime.models[0], InklingSource.folder], id: \.self) { folder in
                let base = folder == InklingSource.folder
                let entry = catalog.models.first { $0.name == folder }
                HStack(spacing: 12) {
                    Image(systemName: "cube").font(.title2).foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(base ? "Inkling Mini · M" : "Inkling Mini · ZUN Q4").font(.headline)
                        Text(base ? "trymirai · Hugging Face · \(memory(InklingSource.total))" :
                            text("Local edition · Uncensored", "Локальная сборка · Uncensored"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if base, catalog.progress != nil {
                        Button(text("Cancel", "Отменить")) { catalog.cancelDownload() }
                    } else if let entry {
                        if !entry.missing.isEmpty {
                            Text(text("Incomplete", "Не все файлы")).foregroundStyle(.secondary)
                        } else if catalog.selection == folder && catalog.inspection != nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button(text("Use", "Выбрать")) { catalog.select(folder) }.disabled(locked || catalog.busy)
                        }
                    } else if base {
                        Button(text("Download", "Скачать")) { catalog.download() }
                            .disabled(locked || catalog.busy || catalog.root == nil)
                    } else {
                        Text(text("Not installed", "Не установлена")).foregroundStyle(.secondary)
                    }
                }.padding(14).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
            }
            if let progress = catalog.progress {
                ProgressView(value: progress)
                Text(progress >= 1 ? text("Checking SHA-256…", "Проверка SHA-256…") :
                    "\(memory(Int64(Double(InklingSource.total) * progress))) / \(memory(InklingSource.total))")
                    .font(.caption.monospacedDigit())
            }
            if !catalog.downloadError.isEmpty || catalog.message != nil {
                Text(catalog.downloadError.isEmpty ? catalog.message ?? "" : catalog.downloadError)
                    .lineLimit(2).foregroundStyle(.secondary)
            }
            HStack {
                Button(text("Choose folder…", "Выбрать папку…")) { catalog.chooseDirectory() }
                    .disabled(locked || catalog.progress != nil)
                Spacer()
                Link("Inkling Mini · Apache 2.0", destination: URL(string: "https://huggingface.co/trymirai/Inkling-2-Mini-M")!)
            }
        }
    }

    private func edit(_ profile: Persona?) {
        editing = profile?.id
        name = profile?.name ?? ""
        instruction = profile?.instruction ?? ""
        limit = profile?.limit ?? runtime.localLimit
        thinking = profile?.thinking ?? runtime.localThinking
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker(text("Profile", "Профиль"), selection: Binding(get: { editing }, set: { id in
                edit(runtime.personas.first { $0.id == id })
            })) {
                Text(text("New profile", "Новый профиль")).tag(UUID?.none)
                ForEach(runtime.personas) { item in Text(item.name).tag(Optional(item.id)) }
            }
            TextField(text("Name · Translator", "Название · Переводчик"), text: $name)
            TextField(text("Translate into English.", "Переводи на английский."), text: $instruction)
            Text(text("Local instruction · 64 input tokens including the question and headers.",
                      "Локальная инструкция · 64 входных токена вместе с вопросом и маркерами."))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(text("Thinking · one question", "Размышления · один вопрос"), isOn: $thinking)
            if thinking {
                Text(text("64 tokens including reasoning", "64 токена вместе с размышлениями")).foregroundStyle(.secondary)
            } else {
                Picker(text("Reply tokens", "Токенов на ответ"), selection: $limit) {
                    ForEach([8, 16, 32, 64], id: \.self) { Text("\($0)").tag($0) }
                }.pickerStyle(.segmented)
            }
            HStack {
                if let editing {
                    Button(text("Delete profile", "Удалить профиль"), role: .destructive) {
                        runtime.personas.removeAll { $0.id == editing }
                        if runtime.persona?.id == editing { runtime.apply(nil) }
                        edit(nil)
                    }
                }
                Spacer()
                Button(text("Save and use", "Сохранить и выбрать")) {
                    let item = Persona(id: editing ?? UUID(), name: title, instruction: instruction,
                                       limit: limit, thinking: thinking)
                    runtime.personas.removeAll { $0.id == item.id }
                    runtime.personas.append(item)
                    runtime.apply(item)
                    catalog.libraryOpen = false
                }.buttonStyle(.borderedProminent).disabled(!valid)
            }
        }.textFieldStyle(.roundedBorder).disabled(locked)
    }
}
