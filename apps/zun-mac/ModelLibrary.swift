import SwiftUI
import UniformTypeIdentifiers

private struct LibraryButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let ink = scheme == .dark ? Color.white : .black
        let active = enabled && (hovered || configuration.isPressed)
        let prominent = primary && enabled
        return configuration.label
            .font(.chat(12, weight: .medium)).lineLimit(1)
            .foregroundStyle(configuration.role == .destructive ? Color.red :
                prominent ? (scheme == .dark ? .black : .white) : ink)
            .padding(.horizontal, 12).frame(minHeight: 30)
            .background(ink.opacity(prominent ? (active ? 0.8 : 0.96) : (active ? 0.14 : 0.065)), in: Capsule())
            .contentShape(Capsule()).opacity(enabled ? 1 : 0.48)
            .onHover { hovered = $0 }
            .animation(reduced ? nil : .easeOut(duration: 0.12), value: active)
    }
}

private extension View {
    func libraryCard(selected: Bool = false) -> some View {
        padding(.horizontal, 14).padding(.vertical, 12)
            .background(.primary.opacity(selected ? 0.09 : 0.04), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private func smallAmount(_ bytes: Int64) -> String {
    bytes > 0 && bytes < gib / 100 ? "< " + memory(gib / 100) : memory(bytes)
}

private func remainingDownload(_ bytes: Int64) -> String {
    text("Remaining: ", "Осталось: ") + smallAmount(bytes)
}

struct ModelTransfer: View {
    @ObservedObject var catalog: Catalog
    let locked: Bool
    var showsStage = true
    var openChat: (() -> Void)? = nil

    var body: some View {
        if let progress = catalog.progress {
            let preparing = catalog.preparingRuntime
            let checking = !preparing && progress >= 1
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    if showsStage {
                        Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        fileName
                        if showsStage {
                            Text(preparing ? text("Preparing chat…", "Подготовка чата…") :
                                checking ? text("Checking files…", "Проверка файлов…") :
                                text("Downloading model", "Скачивание модели"))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if preparing || checking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(progress, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                            .monospacedDigit()
                        Button(text("Pause", "Пауза")) { catalog.pauseDownload() }
                    }
                    Button(text("Cancel", "Отменить"), role: .destructive) { catalog.cancelDownload() }
                }
                if !preparing && !checking {
                    GeometryReader { area in
                        Capsule().fill(.primary.opacity(0.1))
                            .overlay(alignment: .leading) {
                                Rectangle().fill(.primary.opacity(0.85))
                                    .frame(width: area.size.width * min(1, max(0, progress)))
                            }.clipShape(Capsule())
                    }.frame(height: 6)
                        .accessibilityRepresentation {
                            ProgressView(value: progress) { Text(text("Download", "Загрузка")) }
                        }
                    if !catalog.transferDetail.isEmpty {
                        Text(verbatim: catalog.transferDetail)
                            .font(.chat(12)).monospacedDigit().foregroundStyle(.primary.opacity(0.78))
                    }
                }
            }.buttonStyle(LibraryButton()).libraryCard()
        } else if let saved = catalog.resumableDownload {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 12) {
                    Image(systemName: "pause.circle").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        fileName
                        Text((showsStage ? text("Paused", "На паузе") + " · " : "") + memory(saved) + " / " + memory(catalog.downloadSize))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button(text("Resume", "Продолжить")) { catalog.resumeDownload() }
                        .buttonStyle(LibraryButton(primary: true)).disabled(locked || catalog.busy)
                    let discard = text("Discard partial file", "Удалить частичный файл")
                    Button(role: .destructive) { catalog.discardDownload() } label: {
                        Image(systemName: "trash")
                    }.buttonStyle(LibraryButton()).help(discard).accessibilityLabel(discard)
                        .disabled(locked || catalog.busy)
                }
                if catalog.downloadSize > 0 {
                    if saved < catalog.downloadSize {
                        Text(remainingDownload(catalog.downloadSize - saved))
                            .font(.chat(12)).monospacedDigit().foregroundStyle(.primary.opacity(0.78))
                    }
                    ProgressView(value: min(1, Double(saved) / Double(catalog.downloadSize)))
                        .tint(Color.secondary).accessibilityLabel(text("Saved part", "Сохранённая часть"))
                }
            }.libraryCard()
        } else if catalog.downloadError.isEmpty, let title = catalog.installedTitle {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle").font(.title2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(text("Downloaded. The first question starts the model.",
                              "Модель скачана. Запуск — после первого вопроса."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(text("Open in chat", "Открыть в чате")) { catalog.openInstalled(); openChat?() }
                    .buttonStyle(LibraryButton(primary: true)).disabled(locked || catalog.busy)
            }.libraryCard()
        }
        if !catalog.downloadError.isEmpty {
            Label(catalog.downloadError, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).textSelection(.enabled).lineLimit(3).help(catalog.downloadError)
        }
    }

    private var fileName: some View {
        Text(verbatim: catalog.downloadName).font(.headline).lineLimit(1)
            .truncationMode(.middle).help(catalog.downloadName)
    }
}

private struct LibraryTabs: View {
    let titles: [String]
    @Binding var selection: Int
    @Namespace private var indicator
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        HStack(spacing: 2) {
            ForEach(titles.indices, id: \.self) { i in
                Button { selection = i } label: {
                    Text(titles[i]).font(.chat(13, weight: .medium)).fixedSize()
                        .foregroundStyle(selection == i ? Color.primary : .secondary)
                        .padding(.horizontal, 13).frame(height: 30)
                        .background {
                            if selection == i {
                                Capsule().fill(.primary.opacity(0.09)).matchedGeometryEffect(id: "tab", in: indicator)
                            }
                        }.contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(selection == i ? .isSelected : [])
            }
        }
            .animation(reduced ? nil : .smooth(duration: 0.22), value: selection)
    }
}

struct ModelLibrary: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    let windowVisible: Bool
    let waiting: Bool
    @Environment(\.colorScheme) private var scheme
    private var muted: Color { Color(white: scheme == .dark ? 0.69 : 0.35) }
    var openChat: (() -> Void)? = nil
    private func returnToChat() {
        if let openChat { openChat() } else { catalog.libraryOpen = false }
    }
    @ViewState private var previewRAM: Int64?
    @ViewState private var reviewing: ModelImport?
    @ViewState private var checking: Task<Void, Never>?
    @ViewState private var importError = ""
    @ViewState private var targeted = false
    @ViewState private var reviewSelection: UUID?
    @ViewState private var tune: GGUFModel?
    private var canOpen: Bool {
        !locked && runtime.local == nil && !catalog.busy && catalog.progress == nil &&
        !catalog.hasPausedTransfer && catalog.pendingSource == nil
    }

    private func examine(_ urls: [URL], neutrinoOnly: Bool = false) -> Bool {
        guard canOpen, checking == nil, reviewing == nil else { return false }
        guard urls.count == 1, let url = urls.first, url.isFileURL else {
            importError = text("Choose one local model.", "Выберите одну локальную модель.")
            return false
        }
        importError = ""
        let selection = catalog.selectionID
        checking = Task {
            let inspection = Task.detached(priority: .userInitiated) { try? await ModelImport.inspect(url) }
            let result = await withTaskCancellationHandler {
                await inspection.value
            } onCancel: { inspection.cancel() }
            guard !Task.isCancelled else { return }
            checking = nil
            guard tab == 0, canOpen, catalog.selectionID == selection else { return }
            if neutrinoOnly && result?.neutrino == nil {
                importError = text("Check the Neutrino-2 Mac weights, tokenizer, template, config and license files. Draft v4 is optional.",
                                   "Проверьте веса Neutrino-2 для Mac, токенизатор, шаблон, конфигурацию и файлы лицензии. Draft v4 необязателен.")
                return
            }
            guard let result else {
                importError = text("Check the model: choose a complete standalone GGUF or a supported model folder, without symlinks.",
                                   "Проверьте модель: нужен целый одиночный GGUF или поддерживаемая папка модели без символьных ссылок.")
                return
            }
            reviewSelection = selection
            reviewing = result
        }
        return true
    }

    private func pickModel(neutrinoOnly: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = !neutrinoOnly
        panel.allowedContentTypes = [.folder, UTType(filenameExtension: "gguf") ?? .data]
        panel.directoryURL = catalog.root
        if panel.runModal() == .OK { _ = examine(panel.urls, neutrinoOnly: neutrinoOnly) }
    }

    private func review(_ item: ModelImport) -> some View {
        let parent = item.url.deletingLastPathComponent()
        let inspectionOnly = item.url.lastPathComponent == MLXChat.museQAD
        let directory = item.gguf != nil && catalog.root?.path == parent.deletingLastPathComponent().path
            ? parent.deletingLastPathComponent() : parent
        return VStack(alignment: .leading, spacing: 14) {
            Text(item.url.lastPathComponent).font(.title3.bold()).lineLimit(2).truncationMode(.middle)
            Text(item.format + " · " + memory(item.size)).foregroundStyle(.secondary)
            if let model = item.gguf {
                LaunchControls(model: model, runtime: runtime, previewRAM: $previewRAM)
            } else if let inspection = item.inspection {
                let qwen = Mirai.names.contains(item.url.lastPathComponent)
                let required = qwen ? Mirai.minimumAvailable : inspection.estimate?.totalBytes
                if let required {
                    Text(qwen ? "\(Mirai.Window.selected.title) · RAM ≥ \(memory(required))" :
                            "4K · RAM ≈ \(memory(required))").font(.headline)
                    if let free = previewRAM {
                        Text(free < required ? text("Short by ", "Не хватает ") + memory(required - free)
                             : text("Estimated headroom: ", "Расчётный запас: ") + memory(free - required))
                            .foregroundStyle(free < required ? Color.orange : .secondary)
                    }
                }
                if inspectionOnly {
                    Text(text("Inspection only. Choose the GGUF version for chat.",
                              "Только проверка. Для чата выберите версию GGUF.")).foregroundStyle(.orange)
                } else if inspection.weights.shards != nil && MLXChat.executable == nil {
                    Text(text("MLX runtime unavailable.", "Движок MLX недоступен.")).foregroundStyle(.orange)
                }
                if qwen && Mirai.worker == nil {
                    Text(text("Qwen4 runtime unavailable.", "Движок Qwen4 недоступен.")).foregroundStyle(.orange)
                }
            }
            Divider()
            if directory.path != catalog.root?.path {
                Label(text("Switch model library to:", "Сменить каталог моделей на:"), systemImage: "folder")
                Text(verbatim: directory.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
            Text(text("Open in place. No copying or automatic launch. Memory is checked again at launch.",
                      "Файлы останутся на месте. Запуск вручную, с повторной проверкой памяти."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(text("Cancel", "Отмена")) { reviewing = nil }.keyboardShortcut(.cancelAction)
                Button(text("Select model", "Выбрать модель")) {
                    guard canOpen, catalog.selectionID == reviewSelection else { return }
                    reviewing = nil
                    localQuery = ""
                    installedOnly = true
                    catalog.refresh(directory: directory, opening: (item, runtime))
                }.keyboardShortcut(.defaultAction).disabled(inspectionOnly || !canOpen || catalog.selectionID != reviewSelection)
            }
        }.padding(22).frame(width: 440)
    }
    private var needsMemoryPreview: Bool {
        guard windowVisible else { return false }
        switch tab {
        case 0: return reviewing != nil || !installedOnly || (!locked && (!catalog.ggufs.isEmpty ||
            catalog.models.contains { Mirai.names.contains($0.name) && $0.missing.isEmpty }))
        case 1: return !variants.isEmpty || (verifiedOnly && repository == nil && pinned.contains { $0.variant != nil || $0.mirai })
        default: return false
        }
    }
    @ViewState private var editing: UUID?
    @ViewState private var name = ""
    @ViewState private var instruction = ""
    @ViewState private var limit = 32
    @ViewState private var thinking = false
    @ViewState private var strength = 0.0
    @ViewState private var tab = 0
    @ViewState private var query = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var filterFocused: Bool
    @ViewState private var localQuery = ""
    @ViewState private var installedOnly = true
    @ViewState private var verifiedOnly = true
    private var pinned: [ModelSearch.Verified] {
        guard term.count <= (term.contains("://") ? 2048 : 256) else { return [] }
        return ModelSearch.verified(term, ggufOnly: ggufOnly)
    }
    @ViewState private var counters: [String: ModelSearch.Verified.Stats] = [:]
    @ViewState private var statsUnavailable = false
    @ViewState private var matches: [HubModel] = []
    @ViewState private var ggufOnly = false
    @ViewState private var bundle: MLXBundle?
    @ViewState private var repository: HubModel?
    @ViewState private var variants: [GGUFVariant] = []
    @ViewState private var fitsRAM = false
    @ViewState private var searching = false
    @ViewState private var searchNote = ""
    @ViewState private var searchTask: Task<Void, Never>?
    @ViewState private var updateNote = ""
    @ViewState private var updateTask: Task<Void, Never>?
    private var locked: Bool { waiting || runtime.child != nil || runtime.asking || runtime.pendingQuestion != nil }
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        !title.isEmpty && title.count <= 40 && instruction.count <= 160 && (strength == 0 || catalog.canAdapt) &&
        !instruction.contains(where: \.isNewline) &&
        !runtime.personas.contains { $0.id != editing && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if openChat == nil {
                    Button(action: returnToChat) {
                        Image(systemName: "chevron.left").frame(width: 30, height: 30).contentShape(Rectangle())
                    }.buttonStyle(ChatIconStyle(compact: true)).keyboardShortcut(.cancelAction)
                        .accessibilityLabel(text("Back to chat", "Назад в чат")).help(text("Back to chat", "Назад в чат"))
                    Text(text("Models", "Модели")).font(.chat(22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                }
                LibraryTabs(titles: [text("Library", "Библиотека"), text("Find online", "Скачать"),
                                     text("Workshop", "Мастерская")], selection: $tab)
                if openChat != nil { Spacer() }
            }
            if let source = catalog.pendingSource {
                HStack {
                    Text(verbatim: source.file ?? source.model.id).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(text("Reopen download", "Вернуться к загрузке")) {
                        tab = 1
                        showFiles(source)
                    }.disabled(locked || catalog.busy)
                    Button(text("Hide", "Скрыть")) { catalog.forgetSource() }
                }.font(.callout)
            }
            ModelTransfer(catalog: catalog, locked: locked, openChat: openChat)
            switch tab {
            case 1: discovery
            case 2: ScrollView {
                editor.padding(.horizontal, 4).padding(.bottom, 16).frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
            }
            default: models
            }
            Spacer(minLength: 0)
            if locked {
                Text(waiting ? text("Cancel the memory wait to make changes.", "Для изменений отмените ожидание памяти.") :
                     text("End the session to make changes.", "Для изменений завершите сессию."))
                    .foregroundStyle(.secondary)
            }
        }.padding(.horizontal, openChat == nil ? 24 : 18).padding(.bottom, 18)
        .padding(.top, openChat == nil ? 24 : 0)
        .frame(maxWidth: 920, maxHeight: .infinity, alignment: .topLeading).tint(.primary)
        .previewMemory(while: needsMemoryPreview, into: $previewRAM)
        .onAppear {
            edit(runtime.persona)
            openRequestedTab()
        }
        .onChange(of: catalog.openSearch) { openRequestedTab() }
        .onChange(of: catalog.openWorkshop) { openRequestedTab() }
        .onChange(of: catalog.openLocalModels) { openRequestedTab() }
        .sheet(item: $reviewing) { item in
            if let draft = item.neutrino {
                NeutrinoReview(draft: draft, size: item.size, availability: FermionSession.availability,
                    canStart: canOpen && catalog.selectionID == reviewSelection && !runtime.dictating &&
                        runtime.editing == nil && runtime.photo == nil && runtime.interrupted.isEmpty,
                    start: {
                        guard canOpen, let expected = reviewSelection,
                              runtime.startFermion(item, catalog: catalog, expected: expected) else {
                            reviewing = nil
                            importError = text("Check the folder and engine again.", "Повторите проверку папки и движка.")
                            return
                        }
                        reviewing = nil
                        returnToChat()
                    }, close: { reviewing = nil })
            } else {
                review(item)
            }
        }
        .sheet(item: $tune) { model in
            VStack(alignment: .leading, spacing: 14) {
                Text(model.title).font(.chat(18, weight: .semibold)).lineLimit(2).truncationMode(.middle)
                HStack {
                    Label("GGUF · \(memory(model.size))", systemImage: "internaldrive")
                    Spacer()
                    if let free = previewRAM, !locked {
                        Text(text("Available: ", "Доступно: ") + memory(free))
                    }
                }.font(.chat(12)).foregroundStyle(muted).monospacedDigit()
                ScrollView {
                    LaunchControls(model: model, runtime: runtime, previewRAM: $previewRAM)
                        .disabled(locked || catalog.busy)
                }.scrollBounceBehavior(.basedOnSize)
                HStack {
                    Text(text("Settings apply at launch.", "Настройки применятся при запуске."))
                        .font(.chat(12)).foregroundStyle(muted)
                    Spacer()
                    Button(text("Done", "Готово")) { tune = nil }
                        .buttonStyle(LibraryButton(primary: true)).keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(width: 440, height: 336)
        }
        .onDisappear { checking?.cancel(); checking = nil; searchTask?.cancel(); updateTask?.cancel() }
    }

    private func openRequestedTab() {
        guard catalog.libraryOpen else { return }
        if catalog.openLocalModels { tab = 0; catalog.openLocalModels = false }
        if catalog.openSearch { tab = 1; catalog.openSearch = false }
        if catalog.openWorkshop { tab = 2; catalog.openWorkshop = false }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validTerm: Bool { (2...(term.contains("://") ? 2048 : 256)).contains(term.count) }
    private func loadCounters() {
        let items = pinned
        guard verifiedOnly, !items.isEmpty, !searching else { return }
        statsUnavailable = false
        searching = true
        searchTask = Task {
            defer { if !Task.isCancelled { searching = false } }
            await withTaskGroup(of: ModelSearch.Verified.Stats?.self) { group in
                for item in items { group.addTask { try? await ModelSearch.counters(item) } }
                for await stats in group {
                    guard !Task.isCancelled else { return }
                    if let stats { counters[stats.id] = stats }
                    else { statsUnavailable = true }
                }
            }
        }
    }

    private func search(browse: Bool = false, recent: Bool = false) {
        let name = term
        guard !verifiedOnly, validTerm || browse else { return }
        searchTask?.cancel()
        repository = nil
        searchNote = ""
        matches = []
        if name.contains("://") {
            searching = false
            guard let selection = HubSelection(link: name) else {
                searchNote = text("Use a catalog repository or single GGUF link (main or full commit ID).",
                                  "Вставьте ссылку на репозиторий из каталога или отдельный GGUF (main или полный хеш коммита).")
                return
            }
            showFiles(selection)
            return
        }
        searching = true
        searchTask = Task {
            defer { if !Task.isCancelled { searching = false } }
            do {
                let result = try await ModelSearch.find(name, gguf: ggufOnly || browse, recent: recent)
                try Task.checkCancellation()
                matches = result
                if matches.isEmpty { searchNote = text("No models found", "Модели не найдены") }
            } catch {
                if !Task.isCancelled { searchNote = text("The model catalog is unavailable. Try again.",
                                                        "Каталог моделей недоступен. Повторите поиск.") }
            }
        }
    }

    private func showFiles(_ selection: HubSelection) {
        searchTask?.cancel()
        repository = selection.model
        fitsRAM = false
        bundle = nil
        variants = []
        searchNote = ""
        searching = true
        searchTask = Task {
            defer { if !Task.isCancelled { searching = false } }
            do {
                let (result, mlx) = try await selection.choices()
                try Task.checkCancellation()
                variants = result
                bundle = mlx
                if result.isEmpty && selection.file != nil {
                    searchNote = text("This GGUF is missing or has no verified checksum at the selected revision.",
                                      "В выбранной ревизии нет этого GGUF или его контрольной суммы.")
                } else if result.isEmpty && mlx == nil {
                    searchNote = text("No supported MLX bundle or standalone GGUF with checksums.",
                                      "Нет поддерживаемой сборки MLX или отдельного GGUF с контрольными суммами.")
                }
            } catch {
                if !Task.isCancelled { searchNote = text("Cannot read public files.", "Не удалось получить публичные файлы.") }
            }
        }
    }

    private func use(_ model: GGUFModel) {
        catalog.selectGGUF(model)
        returnToChat()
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
            if let bundle { mlxChoice(bundle) }
            if !searchNote.isEmpty { Text(searchNote) }
            if !variants.isEmpty {
                ggufChoices(available: previewRAM)
            }
        }
    }

    private func ggufChoices(available: Int64?) -> some View {
        let visible = variants.filter { variant in
            guard fitsRAM, let available else { return true }
            return GGUFModel.budget(variant.asset.size) <= available
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                if let available {
                    Text(text("Available: ", "Доступно: ") + memory(available))
                    Spacer()
                    Toggle(text("Within RAM estimate", "Хватает памяти по оценке"), isOn: $fitsRAM)
                        .toggleStyle(.checkbox)
                } else {
                    Text(text("RAM estimate unavailable", "Нет данных о доступной памяти"))
                }
            }.font(.callout)
            Text(text("Chat opens after verification. Your first message starts the model.",
                        "После проверки откроется чат. Первое сообщение запустит модель."))
                .font(.caption).foregroundStyle(.secondary)
            if visible.isEmpty {
                Text(text("No variant fits right now. Turn off the filter to see all files.",
                          "Сейчас ни одна сборка не помещается. Снимите фильтр, чтобы увидеть все файлы."))
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(visible) { variant in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: variant.path).lineLimit(2).truncationMode(.middle)
                                GGUFMemoryLabel(size: variant.asset.size, available: available)
                            }
                            Spacer()
                            if let existing = variant.installed(in: catalog.ggufs) {
                                Button(text("Select local", "Выбрать локальную")) { use(existing) }
                                    .disabled(locked || catalog.busy)
                            } else {
                                if catalog.ggufs.contains(where: {
                                    $0.file.lastPathComponent == variant.asset.name && $0.size == variant.asset.size
                                }) {
                                    Button(text("Same name on Mac", "Есть одноимённая")) { tab = 0 }
                                        .help(text("Same size and name. Revision unverified.", "Имя и размер совпадают. Ревизия не проверена."))
                                }
                                downloadButton([variant.asset], title: text("Download", "Скачать")) { catalog.download(variant) }
                                    .disabled(locked || catalog.busy || catalog.progress != nil || catalog.root == nil)
                            }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder private func downloadButton(_ assets: [InklingSource.Asset], title: String,
                                             action: @escaping () -> Void) -> some View {
        let saved = catalog.savedBytes(assets)
        if saved > 0 {
            let remaining = assets.reduce(Int64(0)) { $0 + $1.size } - saved
            let detail = text("Saved: ", "Уже скачано: ") + memory(saved) +
                (remaining > 0 ? " · " + remainingDownload(remaining) : "")
            Button(text("Resume", "Продолжить"), action: action)
                .help(detail).accessibilityValue(detail)
            let discard = text("Delete partial download", "Удалить недокачанные файлы")
            Button(role: .destructive) { catalog.discardPartial(assets) } label: {
                Image(systemName: "trash")
            }.help(discard).accessibilityLabel(discard)
        } else {
            Button(title, action: action)
        }
    }

    private func mlxChoice(_ bundle: MLXBundle) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("MLX · \(bundle.architecture) · \(memory(bundle.total))").font(.headline)
                Text(text("Chat compatibility checked separately.", "Совместимость с чатом проверяется отдельно."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let name = catalog.indexed.first(where: { $0 == bundle.folder || $0 == (bundle.repo as NSString).lastPathComponent }) {
                Button(text("Select local", "Выбрать локальную")) {
                    catalog.select(name)
                    returnToChat()
                }.disabled(locked || catalog.busy)
            } else {
                downloadButton(bundle.assets, title: text("Download MLX", "Скачать MLX")) { catalog.download(bundle: bundle) }
                    .disabled(locked || catalog.busy || catalog.progress != nil || catalog.root == nil)
            }
        }
    }

    private func clearSearch() {
        searchTask?.cancel()
        searching = false
        query = ""
        matches = []
        statsUnavailable = false
        searchNote = ""
        searchFocused = true
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                let hint = text("Model name or repository URL", "Название модели или ссылка на репозиторий")
                TextField("", text: $query)
                    .accessibilityLabel(hint)
                    .overlay(alignment: .leading) {
                        if query.isEmpty {
                            Text(hint).foregroundStyle(.secondary).lineLimit(1)
                                .padding(.leading, 3).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .textFieldStyle(.plain).focused($searchFocused).onSubmit { search() }
                    .onAppear { searchFocused = true }
                if searching { ProgressView().controlSize(.small) }
                if !query.isEmpty || !matches.isEmpty || !searchNote.isEmpty || searching {
                    Button(action: clearSearch) {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 24, height: 24)
                    }.buttonStyle(.plain).accessibilityLabel(text("Clear search", "Очистить поиск"))
                }
            }.padding(.horizontal, 12).frame(height: 38)
                .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(searchFocused ? 0.35 : 0)).allowsHitTesting(false))
            Toggle("GGUF", isOn: $ggufOnly).toggleStyle(.checkbox)
                .help(text("Only search for GGUF files", "Искать только GGUF"))
                .onChange(of: ggufOnly) { if !verifiedOnly && validTerm { search() } }
            if !verifiedOnly {
                Button(text("Search", "Найти")) { search() }
                    .buttonStyle(LibraryButton(primary: true)).disabled(!validTerm || searching)
            }
        }
    }

    private var suggestions: some View {
        HStack(spacing: 12) {
            Button(text("Popular GGUF", "Популярные GGUF")) { query = ""; search(browse: true) }
            Button(text("New GGUF", "Новые GGUF")) { query = ""; search(browse: true, recent: true) }
            Menu(text("Categories", "Категории")) {
                Section("GGUF") {
                    Button(text("Code", "Код")) { query = "Coder"; search(browse: true) }
                    Button(text("Chat", "Общение")) { query = "Instruct"; search(browse: true) }
                    Button(text("Lightweight", "Лёгкие")) { query = "1.5B"; search(browse: true) }
                    Button("Uncensored") { query = "Uncensored"; search(browse: true) }
                }
                Button("ZUN Q4") { tab = 0 }
            }.menuStyle(.borderlessButton).fixedSize()
            Spacer()
            Text(text("Online search sends the query to huggingface.co.", "При поиске в сети запрос отправляется на huggingface.co."))
                .font(.callout).foregroundStyle(.secondary)
        }.buttonStyle(.borderless).tint(.primary)
    }

    @ViewBuilder private var discovery: some View {
        if repository != nil { fileChoices } else { searchPage }
    }

    private var searchPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            searchBar
            if catalog.root == nil && !catalog.busy && !locked && catalog.progress == nil {
                HStack {
                    Label(text("Choose where to save models", "Выберите папку для загрузки моделей"), systemImage: "folder")
                        .font(.chat(12)).foregroundStyle(.secondary)
                    Spacer()
                    Button(text("Choose folder…", "Выбрать папку…")) { catalog.chooseDirectory() }
                        .buttonStyle(LibraryButton(primary: true))
                }
            }
            HStack {
                Toggle(text("Verified builds only", "Только проверенные сборки"), isOn: $verifiedOnly)
                    .toggleStyle(.checkbox)
                    .onChange(of: verifiedOnly) { clearSearch() }
                Spacer()
                if verifiedOnly {
                    if let free = previewRAM, !locked {
                        ViewThatFits(in: .horizontal) {
                            Label(text("Available RAM ≈ ", "Доступно ОЗУ ≈ ") + memory(free), systemImage: "memorychip")
                                .fixedSize()
                            Text("RAM ≈ " + memory(free)).fixedSize()
                            EmptyView()
                        }.font(.chat(12)).monospacedDigit().foregroundStyle(.primary.opacity(0.78))
                    }
                    Button(action: loadCounters) {
                        Label(text("Hub statistics", "Статистика Hub"), systemImage: "chart.bar")
                    }.buttonStyle(LibraryButton()).disabled(searching || pinned.isEmpty)
                        .help(text("Fetch downloads and likes from huggingface.co", "Получить число загрузок и отметок с huggingface.co"))
                }
            }
            if verifiedOnly {
                if statsUnavailable {
                    Text(text("Some statistics are unavailable.", "Часть статистики недоступна.")).font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        if pinned.isEmpty {
                            Text(text("No verified builds found", "Проверенных сборок не найдено")).foregroundStyle(.secondary)
                        }
                        ForEach(pinned) { item in verifiedRow(item) }
                    }
                }
            } else {
            suggestions
            if matches.isEmpty && !searching {
                VStack(spacing: 16) {
                    Image(systemName: "square.stack.3d.up").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                    Text(searchNote.isEmpty ? text("Try a model family", "Семейства моделей") : searchNote)
                        .font(.title3.weight(.medium)).multilineTextAlignment(.center)
                    HStack {
                        ForEach(["Qwen", "Gemma", "Llama", "Mistral", "DeepSeek"], id: \.self) { name in
                            Button(name) { query = name; search() }
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { searchResults }
            }
        }
    }

    private func verifiedRow(_ item: ModelSearch.Verified) -> some View {
        let stats = counters[item.id]
        let downloads = stats?.downloadsAllTime ?? stats?.downloads
        let period = stats?.downloadsAllTime == nil && stats?.downloads != nil ? text(" · 30 days", " · 30 дней") : ""
        return HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.label).font(.chat(14, weight: .medium)).lineLimit(1).truncationMode(.middle).help(item.label)
                HStack(spacing: 12) {
                    Text(item.id).lineLimit(1).truncationMode(.middle)
                    if let downloads { Label(downloads.formatted() + period, systemImage: "arrow.down") }
                    if let likes = stats?.likes { Label(likes.formatted(), systemImage: "heart") }
                }.font(.chat(12)).monospacedDigit().foregroundStyle(.primary.opacity(0.72))
                if item.mirai {
                    Group {
                        Text(text("macOS 27+ · Metal · 32 GiB RAM · 34 GB SSD · 128K / 256K β",
                                  "macOS 27+ · Metal · 32 ГиБ ОЗУ · 34 ГБ SSD · 128K / 256K β"))
                        Text(text("Files: ", "Файлы: ") + memory(Mirai.total) +
                             text(" · Free RAM required: ", " · Свободное ОЗУ ≥ ") + memory(Mirai.minimumAvailable))
                        if let free = previewRAM, !locked, free < Mirai.minimumAvailable {
                            Label(text("RAM shortfall: ", "Не хватает ОЗУ: ") + smallAmount(Mirai.minimumAvailable - free),
                                  systemImage: "exclamationmark.triangle")
                        }
                    }.font(.chat(12)).monospacedDigit()
                } else if let variant = item.variant {
                    GGUFMemoryLabel(size: variant.asset.size, available: previewRAM)
                } else {
                    Text(text("Files: ", "Файлы: ") + memory(InklingSource.total)).font(.chat(12))
                }
            }
            Spacer()
            Group {
                if let variant = item.variant {
                    if SmartSelect.localMatch(variant, in: catalog.ggufs).fileID != nil {
                        Button(text("Verify and open", "Проверить и открыть")) { catalog.installRecommended(variant) }
                    } else {
                        downloadButton([variant.asset], title: text("Download", "Скачать")) { catalog.installRecommended(variant) }
                    }
                } else if item.mirai {
                    miraiAction
                } else if catalog.models.contains(where: { $0.name == InklingSource.folder && $0.missing.isEmpty }) {
                    Button(text("Use", "Выбрать")) { catalog.select(InklingSource.folder); returnToChat() }
                } else {
                    downloadButton(InklingSource.assets, title: text("Download", "Скачать")) { catalog.download() }
                }
            }.disabled(locked || catalog.busy || catalog.progress != nil || catalog.hasPausedTransfer || catalog.root == nil)
        }.buttonStyle(LibraryButton()).libraryCard()
    }

    @ViewBuilder private var miraiAction: some View {
        if Mirai.worker == nil {
            Text(text("Unavailable on this Mac", "Недоступно на этом Mac")).font(.caption)
        } else if let entry = catalog.models.first(where: { $0.name == Mirai.standard }) {
            if entry.missing.isEmpty {
                Button(text("Use", "Выбрать")) { catalog.select(Mirai.standard); returnToChat() }
            } else { Text(text("Incomplete", "Не все файлы")) }
        } else {
            downloadButton(Mirai.assets, title: text("Download", "Скачать")) { catalog.download(mirai: true) }
        }
    }

    private var searchResults: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(matches) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: item.id).lineLimit(1).truncationMode(.middle).font(.headline)
                                HStack(spacing: 10) {
                                    Text(item.format)
                                    if let license = item.tags?.first(where: { $0.hasPrefix("license:") }) {
                                        Text(verbatim: String(license.dropFirst(8))).lineLimit(1)
                                    }
                                    if let size = item.size {
                                        Text(memory(size)).foregroundStyle(size > Int64(catalog.capacity) * gib ? Color.orange : Color.secondary)
                                    }
                                    if let count = item.downloads {
                                        Label(count.formatted(.number.notation(.compactName)), systemImage: "arrow.down")
                                    }
                                }.font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if item.format == "GGUF" || item.format == "MLX" || ggufOnly {
                                Button(text("Files", "Файлы")) { showFiles(HubSelection(item)) }
                            } else if item.supported {
                                Button(text("In ZUN", "В ZUN")) { tab = 0 }.buttonStyle(.borderedProminent)
                            } else if let url = item.link {
                                Link(text("View ↗", "На сайт ↗"), destination: url)
                            }
                        }
                        Divider()
                    }
                }
            }
            if !matches.isEmpty {
                Text(text("Mac · \(catalog.capacity) GiB RAM. File sizes only, not runtime memory.",
                          "Mac · \(catalog.capacity) ГиБ памяти. Указан размер файлов, а не расход памяти."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func localMatch(_ value: String) -> Bool {
        let term = localQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.split(whereSeparator: \.isWhitespace).allSatisfy { value.localizedCaseInsensitiveContains(String($0)) }
    }

    private func standardTitle(_ folder: String) -> String {
        if folder == InklingSource.folder { return "Inkling Mini · M" }
        if Mirai.names.contains(folder), folder != Runtime.models[1] { return folder }
        return folder == Runtime.models[1] ? "Qwen4 35B A3B · Uncensored" : "Inkling Mini · ZUN Q4"
    }

    private var visibleFolders: [String] {
        (Mirai.names + [Runtime.models[0], InklingSource.folder]).filter { folder in
            if hasWorkspace && folder == Runtime.models[1] { return false }
            if Mirai.worker == nil && catalog.indexed.contains(folder) { return false }
            let installed = catalog.models.contains { $0.name == folder && $0.missing.isEmpty }
            let engine = Mirai.names.contains(folder) ? " ZUN Metal DFlash" : ""
            return (!installedOnly || installed) && localMatch(standardTitle(folder) + " " + folder + engine)
        }
    }

    private var models: some View {
        let optimized = hasWorkspace && (!installedOnly || catalog.models.contains { $0.name == Runtime.models[1] && $0.missing.isEmpty }) &&
            localMatch("Qwen4 35B A3B ZUN Metal DFlash Mirai-M Uncensored oMLX MTP")
        let bundles = catalog.indexed.filter {
            (!hasWorkspace || $0 != Runtime.models[1]) && (Mirai.worker == nil || !Mirai.names.contains($0)) &&
                localMatch($0 + " MLX Safetensors")
        }
        let files = catalog.ggufs.filter { localMatch($0.title + " " + $0.file.lastPathComponent + " GGUF") }
        let folders = visibleFolders
        let offerMuse = !installedOnly && !catalog.ggufs.contains(where: { $0.museGlimmer || $0.file.lastPathComponent == GGUFModel.museRelease.path }) &&
            localMatch(GGUFModel.museRelease.path + " " + GGUFModel.museTitle + " GGUF")
        let offerNeutrino = !installedOnly && localMatch("Neutrino-2 Fermion Metal Draft v4")
        let count = files.count + bundles.count + folders.count + (optimized ? 1 : 0)
            + (offerMuse ? 1 : 0) + (offerNeutrino ? 1 : 0)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                LibraryTabs(titles: [text("All", "Все"), text("On this Mac", "На Mac")],
                            selection: Binding(get: { installedOnly ? 1 : 0 }, set: { installedOnly = $0 == 1 }))
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(muted)
                    TextField(text("Filter by name or format", "Название или формат"), text: $localQuery)
                        .textFieldStyle(.plain).focused($filterFocused)
                        .onExitCommand { if localQuery.isEmpty { filterFocused = false } else { localQuery = "" } }
                    if !localQuery.isEmpty {
                        Button { localQuery = ""; filterFocused = true } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(text("Clear filter", "Очистить фильтр"))
                    }
                }.font(.chat(13)).padding(.horizontal, 12).frame(height: 36)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(filterFocused ? muted : .clear).allowsHitTesting(false))
                Button { catalog.refresh() } label: {
                    Label(text("Refresh models", "Обновить список моделей"), systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly).frame(width: 34, height: 34).contentShape(Circle())
                }.buttonStyle(ComposerCircle()).help(text("Refresh models", "Обновить список моделей"))
                    .disabled(locked || catalog.busy || catalog.progress != nil)
                Button { pickModel() } label: {
                    Label(text("Open model…", "Открыть модель…"), systemImage: "plus")
                }.buttonStyle(LibraryButton(primary: true)).disabled(!canOpen || checking != nil).fixedSize()
            }
            HStack {
                Text(text("Models: ", "Моделей: ") + "\(count)").monospacedDigit()
                if needsMemoryPreview, !locked, let free = previewRAM {
                    Label(text("Available RAM ≈ ", "Доступно ОЗУ ≈ ") + memory(free), systemImage: "memorychip")
                        .monospacedDigit().help(text("Rechecked at launch", "Повторная проверка при запуске"))
                }
                Spacer(minLength: 4)
                if checking != nil { ProgressView().controlSize(.small) }
                Text(checking != nil ? text("Checking files…", "Проверка файлов…") :
                     text("Drop a GGUF or model folder", "Перетащите GGUF или папку модели"))
                    .lineLimit(1)
            }.font(.chat(12)).foregroundStyle(muted)
            if !importError.isEmpty { Label(importError, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if count == 0 {
                        emptyResults
                    } else {
                        if optimized {
                            sectionTitle("Workspace", count: 1)
                            OptimizedModelRow(selected: catalog.optimized, locked: locked || catalog.busy, windowVisible: windowVisible)
                        }
                        if !files.isEmpty || offerMuse {
                            sectionTitle("GGUF", count: files.count + (offerMuse ? 1 : 0))
                        }
                        if !files.isEmpty {
                            if !updateNote.isEmpty { Text(updateNote).font(.callout).foregroundStyle(muted) }
                            localGGUFs(files, available: locked ? nil : previewRAM)
                        }
                        if offerMuse {
                            let release = GGUFModel.museRelease
                            modelRow(GGUFModel.museTitle, selected: false) {
                                GGUFMemoryLabel(size: release.asset.size, available: previewRAM)
                            } actions: {
                                downloadButton([release.asset], title: text("Download", "Скачать")) {
                                    catalog.download(release)
                                }.disabled(locked || catalog.root == nil || catalog.busy || catalog.progress != nil)
                            }
                        }
                        if !bundles.isEmpty { sectionTitle("MLX", count: bundles.count) }
                        ForEach(bundles, id: \.self) { name in
                            modelRow(name, selected: !catalog.optimized && catalog.mlx && catalog.selection == name) {
                                Text(name == MLXChat.museQAD ? text("MLX · For chat use the separate GGUF version", "MLX · Для чата используйте отдельную версию GGUF")
                                          : text("Safetensors · MLX check", "Safetensors · проверка MLX"))
                                    .font(.caption).foregroundStyle(.secondary)
                            } actions: {
                                if name != MLXChat.museQAD {
                                    Button(text("Use", "Выбрать")) {
                                        catalog.select(name)
                                        returnToChat()
                                    }.disabled(locked || catalog.busy)
                                }
                            }
                        }
                        if !folders.isEmpty {
                            sectionTitle("ZUN", count: folders.count)
                            standardModels(folders)
                        }
                        if offerNeutrino {
                            modelRow("Neutrino-2 · Mac", selected: catalog.fermionSelected) {
                                Text(FermionSession.availability == .available
                                    ? text("Fermion Metal · Draft v4 optional", "Fermion Metal · Draft v4 по желанию")
                                    : text("File check only · Draft v4 optional", "Только проверка файлов · Draft v4 по желанию"))
                                    .font(.caption).foregroundStyle(.secondary)
                            } actions: {
                                Button(text("Check folder…", "Проверить папку…")) { pickModel(neutrinoOnly: true) }
                                    .disabled(!canOpen || checking != nil)
                            }
                        }
                    }
                    if let message = catalog.message {
                        Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.padding(1)
            }.id(localQuery + (installedOnly ? "-local" : "-all"))
            Divider()
            HStack {
                Button(text("Choose folder…", "Выбрать папку…")) { catalog.chooseDirectory() }
                    .disabled(locked || catalog.busy || catalog.progress != nil)
                if let root = catalog.root {
                    Button(text("Show in Finder", "Открыть в Finder")) { NSWorkspace.shared.open(root) }
                }
                Spacer()
                if !catalog.ggufs.isEmpty {
                    Text(text("GGUF on disk · ", "GGUF на диске · ") + memory(catalog.ggufs.reduce(Int64(0)) { $0 + $1.size }))
                        .font(.chat(12)).foregroundStyle(muted)
                }
            }.buttonStyle(.plain).foregroundStyle(muted).font(.chat(12))
        }.contentShape(Rectangle())
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(targeted && canOpen ? 0.65 : 0), lineWidth: 2)
                .allowsHitTesting(false))
            .dropDestination(for: URL.self) { urls, _ in examine(urls) } isTargeted: { targeted = $0 }
    }

    private func sectionTitle(_ name: String, count: Int) -> some View {
        Text("\(name) · \(count)").font(.chat(12, weight: .semibold)).foregroundStyle(muted)
            .padding(.leading, 8).padding(.top, 10).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
    }

    private var emptyResults: some View {
        VStack(spacing: 12) {
            if catalog.busy {
                ProgressView(text("Checking models…", "Проверка моделей…"))
            } else {
                Image(systemName: "cube").font(.largeTitle).foregroundStyle(.secondary)
                Text(localQuery.isEmpty ? text("No models in this folder", "В этой папке пока нет моделей")
                     : text("No matching models", "Модели не найдены")).font(.headline)
                HStack {
                    Button(text("Show all", "Показать все")) { localQuery = ""; installedOnly = false }
                    Button(text("Find a model", "Найти модель")) { tab = 1 }
                }.buttonStyle(LibraryButton())
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 40)
    }

    private struct OptimizedModelRow: View {
        let selected, locked, windowVisible: Bool
        @ViewState private var live: WorkspaceMenu.Snapshot?
        @ViewState private var checked = false
        @ViewState private var catalogError = ""
        @ViewState private var changing = false

        var body: some View {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "cube")
                    .font(.title3).foregroundStyle(selected ? Color.primary : .secondary)
                    .frame(width: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Qwen4 35B · A3B").font(.chat(14, weight: .semibold))
                        .help(live?.selected.detail ?? "Qwen4")
                    if let live {
                        HStack {
                            Text(live.status)
                            if let ram = live.ram { Text("· \(ram, specifier: "%.1f") ГиБ") }
                            if let speed = live.speed { Text("· \(speed, specifier: "%.1f") ток/с") }
                        }.monospacedDigit().foregroundStyle(.secondary).help(live.contextLabel)
                        if let reason = live.guard { Text(reason).foregroundStyle(.orange) }
                    } else {
                        Text(checked ? text("Server stopped", "Сервер остановлен") : text("Checking…", "Проверка…")).foregroundStyle(.secondary)
                    }
                }.font(.chat(12))
                Spacer()
                if let live {
                    WorkspaceEngineMenu(state: live) { op, parameters in
                        changing = true
                        Task {
                            defer { changing = false }
                            do { _ = try await WorkspaceChat.shared.control(op, parameters: parameters) }
                            catch { catalogError = text("Could not change the model settings.", "Не удалось изменить настройки модели.") }
                            self.live = try? await WorkspaceChat.shared.snapshot()
                        }
                    }.disabled(locked)
                }
                if live?.ready != true {
                    Button(text("Start", "Запустить")) { WorkspaceChat.shared.open(warmup: true) }
                        .buttonStyle(LibraryButton(primary: true))
                        .disabled(locked || !checked || live?.canLoad == false)
                }
                Button(text("Chat", "В чат")) { WorkspaceChat.shared.open() }.buttonStyle(LibraryButton()).disabled(locked)
            }
            .disabled(changing)
            .alert(catalogError, isPresented: Binding(get: { !catalogError.isEmpty }, set: { if !$0 { catalogError = "" } })) {
                Button("OK") { catalogError = "" }
            }
            .libraryCard(selected: selected)
            .task(id: windowVisible) {
                #if !ZUN_WORKSPACE_TEST
                guard windowVisible else { checked = false; return }
                while !Task.isCancelled {
                    let snapshot = try? await WorkspaceChat.shared.snapshot()
                    guard !Task.isCancelled else { return }
                    live = snapshot
                    checked = true
                    do { try await Task.sleep(for: .seconds(3)) } catch { break }
                }
                #endif
            }
        }
    }

    private func modelRow<Detail: View, Actions: View>(_ name: String, selected: Bool, settings: GGUFModel? = nil,
        @ViewBuilder detail: () -> Detail, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: selected ? "checkmark.circle.fill" : "cube")
                .font(.title3).foregroundStyle(selected ? Color.primary : .secondary)
                .frame(width: 26, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: name).font(.chat(14, weight: .medium)).lineLimit(2).truncationMode(.middle).help(name)
                detail()
            }
            Spacer(minLength: 0)
            if let settings {
                Button { tune = settings } label: { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(LibraryButton()).disabled(locked || catalog.busy)
                    .help(text("Launch settings", "Параметры запуска"))
                    .accessibilityLabel(text("Launch settings: ", "Параметры запуска: ") + name)
            }
            if selected {
                Button(text("Back to chat", "В чат"), action: returnToChat)
                    .help(text("Already selected", "Модель уже выбрана"))
            } else {
                actions()
            }
        }.buttonStyle(LibraryButton(primary: selected))
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(.primary.opacity(selected ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private struct GGUFMemoryLabel: View {
        let size: Int64
        let available: Int64?
        var context = 4096
        var required: Int64? = nil

        var body: some View {
            let budget = required ?? GGUFModel.budget(size)
            let caption = text("GGUF file: ", "Файл GGUF: ") + memory(size) +
                text(" · Context: ", " · Контекст: ") + "\(context / 1024)K" +
                text(" · RAM ≈ ", " · ОЗУ ≈ ") + memory(budget)
            Group {
                if let available, available < budget {
                    Text(caption).foregroundStyle(.primary.opacity(0.75))
                    Label(text("RAM shortfall: ", "Не хватает ОЗУ: ") + smallAmount(budget - available), systemImage: "exclamationmark.triangle")
                        .fontWeight(.medium)
                } else if available != nil {
                    Text(caption).foregroundStyle(.primary.opacity(0.75))
                    Label(text("Fits in memory", "По памяти подходит"), systemImage: "checkmark")
                        .foregroundStyle(.primary).fontWeight(.medium)
                } else {
                    Text(caption).foregroundStyle(.primary.opacity(0.75))
                }
            }.font(.chat(12)).monospacedDigit()
        }
    }

    private func localGGUFs(_ files: [GGUFModel], available: Int64?) -> some View {
        LazyVStack(spacing: 3) {
            ForEach(files) { model in
                let plan = runtime.allocation(for: model, available: available)
                modelRow(model.title, selected: !catalog.optimized && catalog.gguf?.id == model.id, settings: model) {
                    GGUFMemoryLabel(size: model.size, available: available, context: plan.tokens,
                                    required: model.budget(context: plan.tokens) + plan.cache.bytes)
                    if let original = (SmartSelect.candidates + [GGUFModel.museRelease]).first(where: { $0.installed(in: [model]) != nil }) {
                        Button(text("Check revision", "Проверить версию")) { checkRevision(original) }
                            .buttonStyle(.link).font(.caption)
                            .help(text("Check against the published file", "Сверить с опубликованным файлом"))
                            .disabled(locked || catalog.progress != nil)
                    }
                } actions: {
                    Button(text("Use", "Выбрать")) { use(model) }.disabled(locked || catalog.busy)
                }
            }
        }
    }

    private func checkRevision(_ original: GGUFVariant) {
        updateTask?.cancel()
        let model = HubModel(id: original.repo, downloads: nil, tags: nil, safetensors: nil)
        updateNote = text("Checking the catalog…", "Проверка каталога…")
        updateTask = Task {
            do {
                let (files, _) = try await HubSelection(model, file: original.path).choices()
                try Task.checkCancellation()
                guard let latest = files.first else { throw URLError(.fileDoesNotExist) }
                updateNote = original.asset.name + (latest.asset.hash == original.asset.hash
                    ? text(" · Same published checksum", " · Опубликованный хеш не изменился")
                     : text(" · Different file available. Open Find online → ", " · Файл изменился. Откройте Скачать → ") + original.repo)
            } catch {
                if !Task.isCancelled { updateNote = text("Unable to compare files.", "Не удалось сравнить файлы.") }
            }
        }
    }

    private func standardModels(_ folders: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(folders, id: \.self) { folder in
                let base = folder == InklingSource.folder
                let qwen = Mirai.names.contains(folder)
                let entry = catalog.models.first { $0.name == folder }
                let installed = entry?.missing.isEmpty == true
                let selected = !catalog.optimized && catalog.gguf == nil && catalog.selection == folder &&
                    installed && (catalog.serverMode || catalog.inspection != nil)
                modelRow(standardTitle(folder), selected: selected) {
                    if qwen && (Mirai.worker != nil || catalog.mirai) {
                        Text("ZUN Metal · DFlash · " + text("Minimum available: ", "Минимум свободно: ") + memory(Mirai.minimumAvailable))
                            .font(.chat(12)).foregroundStyle(muted)
                        if let free = previewRAM, !locked, free < Mirai.minimumAvailable {
                            Label(text("Short by ", "Не хватает ") + memory(Mirai.minimumAvailable - free),
                                  systemImage: "exclamationmark.triangle").font(.chat(12, weight: .medium))
                        }
                        if selected && catalog.mirai {
                            HStack(spacing: 10) {
                                Text(text("Context", "Контекст")).font(.chat(12)).fixedSize().accessibilityHidden(true)
                                Picker(text("Context", "Контекст"), selection: Binding(
                                    get: { runtime.miraiWindow }, set: { runtime.selectMiraiWindow($0) }
                                )) {
                                    Text("128K").tag(Mirai.Window.standard)
                                    Text("256K · beta").tag(Mirai.Window.extended)
                                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(locked || catalog.busy)
                            }
                        }
                    } else {
                        Text(qwen ? text("ZUN · Local server", "ZUN · Локальный сервер") :
                            base ? (installed ? "" : text("Download · ", "Загрузка · ")) + memory(InklingSource.total) :
                            text("Local edition · Uncensored", "Локальная сборка · Uncensored"))
                            .font(.chat(12)).foregroundStyle(muted)
                    }
                } actions: {
                    if let entry {
                        if !entry.missing.isEmpty {
                            Text(text("Incomplete", "Не все файлы")).foregroundStyle(.secondary)
                        } else {
                            Button(text("Use", "Выбрать")) {
                                catalog.select(folder)
                                if qwen { returnToChat() }
                            }.disabled(locked || catalog.busy)
                        }
                    } else if folder == Mirai.standard {
                        miraiAction.disabled(locked || catalog.busy || catalog.root == nil || catalog.progress != nil || catalog.hasPausedTransfer)
                    } else if base {
                        downloadButton(InklingSource.assets, title: text("Download", "Скачать")) { catalog.download() }
                            .disabled(locked || catalog.busy || catalog.root == nil || catalog.progress != nil)
                    } else {
                        Text(text("Not installed", "Не установлена")).foregroundStyle(.secondary)
                    }
                }
            }
            if let local = catalog.localModel, folders.contains(local), let plan = catalog.inspection?.estimate {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(text("Memory estimate · 4K", "Оценка памяти · 4K"),
                                   value: "\(memory(plan.totalBytes)) / \(catalog.capacity) \(text("GiB", "ГиБ"))")
                    ProgressView(value: min(1, Double(plan.totalBytes) / Double(ProcessInfo.processInfo.physicalMemory)))
                        .tint(plan.totalBytes > Int64(ProcessInfo.processInfo.physicalMemory) ? Color.red : .primary)
                    Text(text("Weights, KV cache, history and reserve. Planning only.",
                              "Веса, кеш KV, история и резерв. Расчётный сценарий."))
                        .font(.caption).foregroundStyle(.secondary)
                }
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

    private func preset(_ title: String, _ symbol: String, _ prompt: String) -> some View {
        Button {
            name = title
            instruction = prompt
        } label: {
            Label(title, systemImage: symbol).frame(maxWidth: .infinity)
        }.controlSize(.large).help(prompt)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(editing == nil ? text("New profile", "Новый профиль") : text("Edit profile", "Изменить профиль"))
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if !runtime.personas.isEmpty {
                Picker(text("Profile", "Профиль"), selection: Binding(get: { editing }, set: { id in
                    edit(runtime.personas.first { $0.id == id })
                })) {
                    Text(text("New profile", "Новый профиль")).tag(UUID?.none)
                    ForEach(runtime.personas) { item in Text(item.name).tag(Optional(item.id)) }
                }
            }
            if editing == nil {
                HStack {
                    preset(text("Editor", "Редактор"), "pencil",
                           text("Edit for clarity. Keep my tone.", "Упрости текст, сохрани мой стиль."))
                    preset(text("Developer", "Разработчик"), "chevron.left.forwardslash.chevron.right",
                           text("Show working code, then explain it.", "Покажи код, затем объясни его."))
                    preset(text("Translator", "Переводчик"), "globe",
                           text("Translate into English. Keep the tone.", "Переведи на английский, сохрани тон."))
                }
            }
            Text(text("Name", "Название")).font(.headline)
            TextField(text("Translator", "Переводчик"), text: $name)
                .accessibilityLabel(text("Name", "Название")).controlSize(.large)
            if title.count > 40 {
                Text(text("Use up to 40 characters.", "Сократите название до 40 символов.")).foregroundStyle(.orange)
            } else if runtime.personas.contains(where: { $0.id != editing && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }) {
                Text(text("Name already in use.", "Такое название уже есть.")).foregroundStyle(.orange)
            }
            HStack {
                Text(text("Instruction", "Инструкция")).font(.headline)
                Spacer()
                Text("\(instruction.count) / 160").monospacedDigit()
                    .foregroundStyle(instruction.count > 160 ? Color.orange : .secondary)
            }
            TextField(text("How should ZUN respond?", "Как ZUN должен отвечать?"), text: $instruction, axis: .vertical)
                .lineLimit(2...4).accessibilityLabel(text("Instruction", "Инструкция"))
            if instruction.contains(where: \.isNewline) {
                Text(text("Remove line breaks.", "Уберите переносы строк.")).foregroundStyle(.orange)
            }
            if strength > 0 && !catalog.canAdapt {
                Text(text("Adapter unavailable. Set LoRA to 0%.", "Адаптер недоступен. Установите LoRA на 0%."))
                    .foregroundStyle(.orange)
            }
            DisclosureGroup {
                responseOptions.padding(.vertical, 8)
            } label: {
                HStack {
                    Text(text("Response settings", "Параметры ответа"))
                    if thinking { Text(text("Thinking", "Размышления")).foregroundStyle(.secondary) }
                    if strength > 0 { Text("LoRA \(Int(strength))%").foregroundStyle(.secondary) }
                }
            }
            profileActions
        }.textFieldStyle(.roundedBorder).disabled(locked)
    }

    private var responseOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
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
        }
    }

    private var profileActions: some View {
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
                returnToChat()
            }.buttonStyle(.borderedProminent).disabled(!valid)
        }
    }
}
