import SwiftUI

struct Persona: Codable, Identifiable {
    let id: UUID
    let name, instruction: String
    let limit: Int
    let thinking: Bool
    let lora: Int?
}

struct ModelLibrary: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ViewState private var editing: UUID?
    @ViewState private var name = ""
    @ViewState private var instruction = ""
    @ViewState private var limit = 32
    @ViewState private var thinking = false
    @ViewState private var strength = 0.0
    @ViewState private var tab = 0
    @ViewState private var query = ""
    @ViewState private var matches: [HubModel] = []
    @ViewState private var ggufOnly = true
    @ViewState private var repository: HubModel?
    @ViewState private var variants: [GGUFVariant] = []
    @ViewState private var searching = false
    @ViewState private var searchNote = ""
    @ViewState private var searchTask: Task<Void, Never>?
    private var locked: Bool { runtime.child != nil || runtime.asking }
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        !title.isEmpty && title.count <= 40 && instruction.count <= 160 && (strength == 0 || catalog.canAdapt) &&
        !instruction.contains(where: \.isNewline) &&
        !runtime.personas.contains { $0.id != editing && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("ZUN", systemImage: "cube").font(.headline)
                Spacer()
                Picker("", selection: $tab) {
                    Text(text("Models", "Модели")).tag(0)
                    Text(text("Search", "Поиск")).tag(1)
                    Text(text("My profiles", "Мои профили")).tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 298)
                Spacer()
                Button(text("Done", "Готово")) { catalog.libraryOpen = false }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let progress = catalog.progress {
                HStack {
                    Text(catalog.downloadName).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(progress >= 1 ? text("Checking SHA-256…", "Проверка SHA-256…") :
                        "\(memory(Int64(Double(catalog.downloadSize) * progress))) / \(memory(catalog.downloadSize))")
                    Button(text("Cancel", "Отменить")) { catalog.cancelDownload() }
                }.font(.caption.monospacedDigit())
                ProgressView(value: progress)
            } else if !catalog.downloadError.isEmpty {
                Text(catalog.downloadError).foregroundStyle(.orange).lineLimit(2)
            }
            switch tab {
            case 1: discovery
            case 2: editor
            default: ScrollView { models }
            }
            Spacer(minLength: 0)
            if locked {
                Text(text("End the session to make changes.", "Для изменений завершите сессию."))
                    .foregroundStyle(.secondary)
            }
        }.padding(24).frame(width: 660, height: 510).tint(.orange)
        .onAppear {
            edit(runtime.persona)
            if catalog.openSearch { tab = 1; catalog.openSearch = false }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func search() {
        let name = term
        guard (2...256).contains(name.count) else { return }
        searchTask?.cancel()
        repository = nil
        searchNote = ""
        matches = []
        if name.contains("://") {
            searching = false
            guard let url = URL(string: name), url.scheme == "https", url.host == "huggingface.co",
                  url.user == nil, url.password == nil, url.port == nil,
                  url.pathComponents.count >= 3 else {
                searchNote = text("Paste a Hugging Face model link.", "Вставьте ссылку на модель Hugging Face.")
                return
            }
            let id = url.pathComponents[1...2].joined(separator: "/")
            let item = HubModel(id: id, downloads: nil, tags: nil, safetensors: nil)
            guard item.link != nil else { searchNote = text("Invalid link.", "Некорректная ссылка."); return }
            showFiles(item)
            return
        }
        searching = true
        searchTask = Task {
            defer { if !Task.isCancelled { searching = false } }
            do {
                let result = try await ModelSearch.find(name, gguf: ggufOnly)
                try Task.checkCancellation()
                matches = result
                if matches.isEmpty { searchNote = text("No models found", "Модели не найдены") }
            } catch {
                if !Task.isCancelled { searchNote = text("Hugging Face is unavailable. Try again.",
                                                        "Hugging Face недоступен. Повторите поиск.") }
            }
        }
    }

    private func showFiles(_ item: HubModel) {
        searchTask?.cancel()
        repository = item
        variants = []
        searchNote = ""
        searching = true
        searchTask = Task {
            defer { if !Task.isCancelled { searching = false } }
            do {
                let result = try await GGUFVariant.list(item)
                try Task.checkCancellation()
                variants = result
                if result.isEmpty {
                    searchNote = text("No standalone GGUF with a checksum.", "Нет отдельных GGUF с контрольной суммой.")
                }
            } catch {
                if !Task.isCancelled { searchNote = text("Cannot read public files.", "Не удалось получить публичные файлы.") }
            }
        }
    }

    private func use(_ model: GGUFModel) {
        catalog.selectGGUF(model)
        catalog.libraryOpen = false
    }

    private var fileChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(text("Back", "Назад")) {
                    searchTask?.cancel()
                    searching = false
                    repository = nil
                    searchNote = ""
                }
                Text(repository?.id ?? "").font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if searching { ProgressView().controlSize(.small) }
            }
            Text(text("Select one GGUF file. Q4_K_M is a good starting point.",
                      "Выберите один файл GGUF. Для начала подойдёт Q4_K_M.")).foregroundStyle(.secondary)
            if !searchNote.isEmpty { Text(searchNote) }
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(variants) { variant in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: variant.path).lineLimit(2).truncationMode(.middle)
                                let big = variant.asset.size + 5 * gib > Int64(catalog.capacity) * gib
                                Text(memory(variant.asset.size) + (big ? text(" · May not fit", " · Может не поместиться") : ""))
                                    .font(.caption).foregroundStyle(big ? Color.orange : .secondary)
                            }
                            Spacer()
                            if let existing = catalog.ggufs.first(where: {
                                $0.file.deletingLastPathComponent().lastPathComponent == variant.folder ||
                                ($0.file.lastPathComponent == variant.asset.name && $0.size == variant.asset.size)
                            }) {
                                Button(text("Select local", "Выбрать локальную")) { use(existing) }
                                    .disabled(locked || catalog.busy)
                            } else {
                                Button(text("Download", "Скачать")) { catalog.download(variant) }
                                    .disabled(locked || catalog.busy || catalog.progress != nil || catalog.root == nil)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private var discovery: some View {
        VStack(alignment: .leading, spacing: 12) {
            if repository != nil { fileChoices } else {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(text("Model name or Hugging Face URL", "Название или ссылка Hugging Face"), text: $query)
                    .textFieldStyle(.plain).onSubmit { search() }
                if searching { ProgressView().controlSize(.small) }
                Toggle("GGUF", isOn: $ggufOnly).toggleStyle(.checkbox)
                    .onChange(of: ggufOnly) { if term.count >= 2 { search() } }
                Button(text("Search", "Найти")) { search() }
                    .disabled(!(2...256).contains(term.count) || searching)
            }.padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            if matches.isEmpty && !searching {
                Text(searchNote.isEmpty ? text("Try a model name", "Попробуйте название модели") : searchNote)
                    .font(.headline)
                HStack {
                    ForEach(["Qwen", "Gemma", "Llama", "Mistral", "DeepSeek"], id: \.self) { name in
                        Button(name) { query = name; search() }
                    }
                }
                Text(text("Search sends the name to Hugging Face. Choose public single-file GGUF models for llama.cpp.",
                          "Поиск отправляет название на Hugging Face. Для llama.cpp выбирайте публичные модели в одном файле GGUF."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(matches) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: item.id).lineLimit(1).truncationMode(.middle).font(.headline)
                                HStack(spacing: 10) {
                                    Text(item.format)
                                    if let size = item.size {
                                        Text(memory(size)).foregroundStyle(size > Int64(catalog.capacity) * gib ? Color.orange : Color.secondary)
                                    }
                                    if let count = item.downloads {
                                        Label(count.formatted(.number.notation(.compactName)), systemImage: "arrow.down")
                                    }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.format == "GGUF" || ggufOnly {
                                Button(text("Choose file", "Выбрать файл")) { showFiles(item) }
                            } else if item.supported {
                                Button(text("In Studio", "В Studio")) { tab = 0 }.buttonStyle(.borderedProminent)
                            } else if let url = item.link {
                                Link(text("View ↗", "На сайт ↗"), destination: url)
                            }
                        }
                        Divider()
                    }
                }
            }
            Text(text("Mac · \(catalog.capacity) GiB RAM. File sizes only, not runtime memory.",
                      "Mac · \(catalog.capacity) ГиБ памяти. Указан размер файлов, а не расход памяти."))
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var models: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(text("On this Mac", "На этом Mac")).font(.title2.bold())
                Spacer()
                Button(text("Refresh", "Обновить")) { catalog.refresh() }
                    .disabled(locked || catalog.busy || catalog.progress != nil)
                Text(memory(Int64(catalog.capacity) * gib)).foregroundStyle(.secondary)
            }
            ForEach(catalog.ggufs) { model in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: model.title).font(.headline).lineLimit(2)
                        Text("GGUF · llama.cpp · \(memory(model.size))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(text("Use", "Выбрать")) { use(model) }.disabled(locked || catalog.busy)
                }.padding(14).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
            }
            ForEach([Runtime.models[1], Runtime.models[0], InklingSource.folder], id: \.self) { folder in
                let base = folder == InklingSource.folder
                let qwen = folder == Runtime.models[1]
                let entry = catalog.models.first { $0.name == folder }
                HStack(spacing: 12) {
                    Image(systemName: "cube").font(.title2).foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(qwen ? "Qwen4 35B A3B · Uncensored" : base ? "Inkling Mini · M" : "Inkling Mini · ZUN Q4").font(.headline)
                        Text(qwen ? text("Mirai-M · Local server ZUN 0.1", "Mirai-M · Локальный сервер ZUN 0.1") :
                            base ? "trymirai · Hugging Face · \(memory(InklingSource.total))" :
                            text("Local edition · Uncensored", "Локальная сборка · Uncensored"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let entry {
                        if !entry.missing.isEmpty {
                            Text(text("Incomplete", "Не все файлы")).foregroundStyle(.secondary)
                        } else if catalog.selection == folder && catalog.inspection != nil {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button(text("Use", "Выбрать")) {
                                catalog.select(folder)
                                if qwen { catalog.libraryOpen = false }
                            }.disabled(locked || catalog.busy)
                        }
                    } else if base {
                        Button(text("Download", "Скачать")) { catalog.download() }
                            .disabled(locked || catalog.busy || catalog.root == nil || catalog.progress != nil)
                    } else {
                        Text(text("Not installed", "Не установлена")).foregroundStyle(.secondary)
                    }
                }.padding(14).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
            }
            if catalog.localModel != nil, let plan = catalog.inspection?.estimate {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(text("Memory estimate · 4K", "Оценка памяти · 4K"),
                                   value: "\(memory(plan.totalBytes)) / \(catalog.capacity) \(text("GiB", "ГиБ"))")
                    ProgressView(value: min(1, Double(plan.totalBytes) / Double(ProcessInfo.processInfo.physicalMemory)))
                        .tint(plan.totalBytes > Int64(ProcessInfo.processInfo.physicalMemory) ? .red : .orange)
                    Text(text("Weights, KV cache, history and reserve. Planning only.",
                              "Веса, кеш KV, история и резерв. Расчётный сценарий."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let message = catalog.message {
                Text(message)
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
        strength = Double(profile?.lora ?? 0)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 11) {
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
            HStack {
                Text("LoRA · Uncensored")
                Slider(value: $strength, in: 0...100, step: 5)
                    .disabled(!catalog.canAdapt && strength == 0)
                Text("\(Int(strength))%").monospacedDigit().frame(width: 45, alignment: .trailing)
            }
            Text(catalog.canAdapt
                 ? text("Mini M · experimental · 0% disables the adapter.", "Mini M · эксперимент · 0% отключает адаптер.")
                 : text("Select Mini M and install its local LoRA first.", "Выберите Mini M и добавьте локальный адаптер LoRA."))
                .font(.caption).foregroundStyle(.secondary)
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
                                       limit: limit, thinking: thinking, lora: strength > 0 ? Int(strength) : nil)
                    runtime.personas.removeAll { $0.id == item.id }
                    runtime.personas.append(item)
                    runtime.apply(item)
                    catalog.libraryOpen = false
                }.buttonStyle(.borderedProminent).disabled(!valid)
            }
        }.textFieldStyle(.roundedBorder).disabled(locked)
    }
}
