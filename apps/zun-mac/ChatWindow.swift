import SwiftUI
import UniformTypeIdentifiers

struct ChatWindow: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ObservedObject var route: Route
    let show: (Page) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @AppStorage("appearance") private var theme = "system"
    @ViewState private var sidebar = true
    @ViewState private var inspector = false
    @ViewState private var metrics = false
    @ViewState private var search = ""
    @ViewState private var archive: ChatRecord?
    @ViewState private var transferError = ""
    @ViewState private var entered = false
    @ViewState private var followBottom = true
    @ViewState private var smartOpen = false
    @ViewState private var snapshot: SmartSelect?
    @AppStorage("studioGoal") private var goal: SmartSelect.Goal = .chat
    @AppStorage("studioMode") private var mode: SmartSelect.Mode = .auto
    @AppStorage("studioIdle") private var idle = 0
    @AppStorage("studioExpert") private var expert = false
    @ViewState private var attachment = ""
    @ViewState private var attachmentError = ""
    @ViewState private var voiceHelp = false
    @ViewState private var confirmStorage = false
    @FocusState private var focused: Bool
    @FocusState private var searchingChats: Bool
    @ViewState private var requestSearch = false

    private var surface: Color { Color(white: scheme == .dark ? 0.115 : 1) }
    private var panel: Color { Color(white: scheme == .dark ? 0.095 : 0.968) }
    private var messages: [Message] { archive?.messages ?? runtime.messages }
    private var external: Bool { runtime.child != nil && runtime.local == nil }
    private var ended: Bool { runtime.child == nil && !runtime.messages.isEmpty }
    private var model: String {
        if catalog.serverMode { return catalog.serverTitle }
        if let name = runtime.status.model, external { return name }
        return catalog.localModel != nil
            ? runtime.persona?.name ?? catalog.localTitle : text("Choose model", "Выбрать модель")
    }
    private var canSend: Bool {
        archive == nil && !runtime.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            runtime.canSubmit(catalog)
    }
    private var busy: Bool { archive == nil && runtime.asking && runtime.local?.checking != true }
    private var partial: Bool { archive == nil && !runtime.interrupted.isEmpty && !busy }
    private var empty: Bool { messages.isEmpty && !busy && !partial }
    private var canChoose: Bool {
        empty && archive == nil && runtime.child == nil && runtime.local == nil && !runtime.asking
    }
    private var noModels: Bool {
        catalog.ggufs.isEmpty && !catalog.models.contains { $0.missing.isEmpty }
    }
    private var choosing: Bool {
        canChoose && (smartOpen || (catalog.root != nil && !catalog.busy && noModels))
    }
    private var motion: Animation? { reducedMotion ? nil : .smooth(duration: 0.18) }
    private var lift: AnyTransition {
        reducedMotion ? .identity : .opacity.combined(with: .offset(y: 4))
    }

    private var showingChat: Bool { route.page == .chat && !catalog.libraryOpen }

    var body: some View {
        ZStack {
            conversation
                .opacity(showingChat ? 1 : 0)
                .disabled(!showingChat)
                .allowsHitTesting(showingChat)
                .accessibilityHidden(!showingChat)
            if catalog.libraryOpen {
                ModelLibrary(catalog: catalog, runtime: runtime)
                    .padding(.top, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(surface)
            } else if route.page != .chat {
                SettingsWindow(catalog: catalog, runtime: runtime, route: route,
                               openChat: { show(.chat) }) { preferences }
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        .ignoresSafeArea()
        .tint(.orange)
        .animation(motion, value: showingChat)
        .onChange(of: catalog.libraryOpen) { if catalog.libraryOpen { route.page = .chat } }
        .onChange(of: showingChat) {
            if !showingChat { searchingChats = false; requestSearch = false }
            focused = showingChat && archive == nil && !choosing && !runtime.asking
        }
        .onChange(of: theme) { applyTheme() }
    }

    private var conversation: some View {
        GeometryReader { geo in
            let left = sidebar && (!inspector || geo.size.width >= 1050)
            HStack(spacing: 0) {
                if left {
                    history.frame(width: 235).background(panel)
                        .overlay(alignment: .trailing) { Divider() }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                VStack(spacing: 0) {
                    toolbar(left: left)
                    if choosing {
                        smartSelect.transition(lift)
                    } else {
                        if empty {
                            GeometryReader { area in
                                ScrollView {
                                    welcome.padding(.vertical, 16).frame(minHeight: area.size.height)
                                }
                            }.transition(lift)
                        } else { feed.transition(lift) }
                        footer.frame(maxWidth: 820).padding(.horizontal, 26).padding(.bottom, 20)
                            .opacity(entered ? 1 : 0).offset(y: entered ? 0 : 12)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(surface)
                if inspector {
                    details.frame(width: 268).background(panel).overlay(alignment: .leading) { Divider() }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(motion, value: inspector)
            .animation(motion, value: left)
            .animation(motion, value: empty)
            .animation(motion, value: archive?.id)
            .animation(motion, value: runtime.problem)
        }
        .frame(minWidth: 820, minHeight: 540)
        .ignoresSafeArea()
        .tint(.orange)
        .overlay(alignment: .top) {
            if let name = catalog.completedDownload {
                HStack {
                    Label(text("Download complete", "Загрузка завершена"), systemImage: "checkmark.circle.fill")
                    Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                    Button(text("Dismiss", "Закрыть")) { catalog.completedDownload = nil }
                }.padding(12).frame(maxWidth: 470).background(.regularMaterial, in: Capsule())
                    .padding(.top, 56).task(id: name) {
                        try? await Task.sleep(for: .seconds(6))
                        if !Task.isCancelled, catalog.completedDownload == name { catalog.completedDownload = nil }
                    }
            }
        }
        .sheet(isPresented: Binding(get: { !attachment.isEmpty }, set: { if !$0 { attachment = "" } })) {
            VStack(alignment: .leading, spacing: 14) {
                Text(text("Review before inserting", "Проверьте текст перед вставкой")).font(.headline)
                Text(text("Remove private data and secrets. Nothing is sent until you submit.",
                          "Уберите личные данные и секреты. Текст попадёт в черновик, не в запрос."))
                TextEditor(text: $attachment).font(.body.monospaced())
                HStack {
                    Button(text("Cancel", "Отменить")) { attachment = "" }
                    Spacer()
                    Button(text("Insert in draft", "Вставить в черновик")) {
                        runtime.draft += (runtime.draft.isEmpty ? "" : "\n\n") + attachment
                        attachment = ""
                        focused = true
                    }.disabled(runtime.asking || runtime.pendingQuestion != nil || attachment.utf8.count > 8192)
                }
            }.padding(20).frame(width: 520, height: 380)
        }
        .onAppear {
            applyTheme()
            focused = true
            withAnimation(motion) { entered = true }
        }
        .onChange(of: catalog.selectionID) { if catalog.selection != nil { smartOpen = false } }
        .onChange(of: canChoose) { if !canChoose { smartOpen = false } }
        .onChange(of: choosing) { if showingChat && !choosing && canChoose && !searchingChats { focused = true } }
        .onChange(of: catalog.selection) {
            runtime.clearServerNote()
            if let selected = catalog.selection, selected != InklingSource.folder, runtime.persona?.lora != nil {
                runtime.apply(nil)
            }
        }
        .onChange(of: catalog.serverMode) { runtime.clearServerNote() }
        .onChange(of: runtime.asking) {
            if showingChat && !runtime.asking && !searchingChats && archive == nil && !choosing { focused = true }
        }
    }

    private func applyTheme() {
        NSApp.appearance = theme == "system" ? nil : NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
    }

    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle()).foregroundStyle(.secondary).help(title).accessibilityLabel(title)
    }

    private func fresh() {
        searchingChats = false
        archive = nil
        search = ""
        runtime.newChat()
        focused = true
    }

    private func toolbar(left: Bool) -> some View {
        HStack(spacing: 8) {
            if !left {
                icon("sidebar.left", text("Show chats", "Показать чаты")) {
                    sidebar = true
                    inspector = false
                }.padding(.leading, 72)
                icon("square.and.pencil", text("New chat", "Новый чат"), action: fresh)
                    .keyboardShortcut("n")
                icon("magnifyingglass", text("Search chats", "Поиск чатов")) {
                    requestSearch = true
                    inspector = false
                    sidebar = true
                }.keyboardShortcut("k")
            }
            if !choosing, archive == nil {
                Menu { modelChoices } label: {
                    Label(model, systemImage: "cube").lineLimit(1).truncationMode(.middle)
                }.menuStyle(.borderlessButton).frame(maxWidth: 240)
                    .disabled(runtime.child != nil || runtime.asking || catalog.busy || catalog.progress != nil)
            }
            Spacer(minLength: 0)
            if let progress = catalog.progress {
                Button { catalog.libraryOpen = true } label: {
                    HStack(spacing: 7) {
                        if catalog.preparingRuntime || progress >= 1 {
                            ProgressView().controlSize(.small)
                            Text(catalog.preparingRuntime ? text("Preparing", "Подготовка") : text("Checking", "Проверка"))
                        } else {
                            Image(systemName: "arrow.down.circle")
                            ProgressView(value: progress).frame(width: 64)
                            Text(progress, format: .percent.precision(.fractionLength(0)).rounded(rule: .down)).monospacedDigit()
                        }
                    }.font(.caption)
                }.buttonStyle(.plain).help(catalog.downloadName)
            } else if catalog.hasPausedTransfer || !catalog.downloadError.isEmpty {
                Button { catalog.libraryOpen = true } label: {
                    if catalog.downloadError.isEmpty {
                        Label(text("Paused", "На паузе"), systemImage: "pause.circle")
                    } else {
                        Label(text("Download issue", "Ошибка загрузки"), systemImage: "exclamationmark.triangle")
                    }
                }.buttonStyle(.borderless).font(.caption).help(catalog.downloadName)
            }
            if runtime.child != nil && !runtime.asking {
                Button(runtime.stopTitle) { runtime.stop() }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .disabled(runtime.status.state == "stopping")
            }
            icon("slider.horizontal.3", text("Chat parameters", "Параметры чата")) { inspector.toggle() }
            if !left { icon("gearshape", text("Settings", "Настройки")) { show(.preferences) } }
        }.padding(.horizontal, 18).frame(height: 60)
            .overlay(alignment: .bottom) { Divider() }
    }

    private func shortcut(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true))
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                ZunFox(size: 32, mood: foxMood).foregroundStyle(.orange)
                Text("ZUN").font(.system(size: 18, weight: .semibold))
                Spacer()
                icon("sidebar.left", text("Hide chats", "Скрыть чаты")) { sidebar = false }
            }.padding(.top, 38).padding(.bottom, 5)
            Button(action: fresh) {
                Label(text("New chat", "Новый чат"), systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(11)
                    .background(surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.09)))
            }.buttonStyle(.plain).keyboardShortcut("n")
            HStack {
                Button { searchingChats = true } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                }.buttonStyle(.plain).keyboardShortcut("k")
                    .accessibilityLabel(text("Search chats", "Поиск чатов"))
                TextField(text("Search chats", "Поиск чатов"), text: $search).textFieldStyle(.plain)
                    .focused($searchingChats)
                    .onAppear {
                        if requestSearch { searchingChats = true; requestSearch = false }
                    }
                    .onExitCommand {
                        if search.isEmpty {
                            searchingChats = false
                            focused = archive == nil && !choosing && !runtime.asking
                        } else { search = "" }
                    }
                if !search.isEmpty {
                    Button { search = ""; searchingChats = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(text("Clear search", "Очистить поиск"))
                } else if !searchingChats {
                    Text("⌘K").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }.padding(9).overlay(RoundedRectangle(cornerRadius: 9)
                .stroke(searchingChats ? Color.orange.opacity(0.8) : Color.primary.opacity(0.12)))
            VStack(spacing: 1) {
                shortcut(Page.models.title, Page.models.symbol) { catalog.libraryOpen = true }
                shortcut(text("Workshop", "Мастерская"), "slider.horizontal.3") {
                    catalog.openWorkshop = true
                    catalog.libraryOpen = true
                }
                shortcut(Page.status.title, Page.status.symbol) { show(.status) }
            }
            Divider()
            Text(text("Chats", "Чаты")).font(.caption.bold()).foregroundStyle(.secondary).padding(.leading, 10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    let results = runtime.history.filter { matches($0.messages) }
                    if results.isEmpty && (runtime.messages.isEmpty || !matches(runtime.messages)) {
                        Text(search.isEmpty ? text("Your chats will appear here", "Здесь появятся ваши чаты") :
                                text("No matching chats", "Чаты не найдены"))
                            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 10)
                    }
                    if let title = runtime.messages.first?.content, matches(runtime.messages) {
                        row(title, selected: archive == nil) { archive = nil; focused = !runtime.asking }
                    }
                    ForEach(results) { item in
                        row(item.title, selected: archive?.id == item.id) { archive = item }
                            .contextMenu {
                                Button(text("Delete", "Удалить"), role: .destructive) {
                                    if archive?.id == item.id { archive = nil }
                                    runtime.history.removeAll { $0.id == item.id }
                                }
                            }
                    }
                }
            }
            Divider()
            shortcut(text("Settings", "Настройки"), "gearshape") { show(.preferences) }
            Picker(text("Theme", "Тема"), selection: $theme) {
                Text(text("Light", "Светлая")).tag("light")
                Text(text("Dark", "Тёмная")).tag("dark")
                Text(text("Auto", "Авто")).tag("system")
            }.labelsHidden().pickerStyle(.segmented).padding(.bottom, 14)
        }.padding(.horizontal, 14)
    }

    private func matches(_ turns: [Message]) -> Bool {
        search.isEmpty || turns.contains { $0.content.localizedCaseInsensitiveContains(search) }
    }

    private func row(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Circle().fill(selected ? Color.orange : Color.secondary.opacity(0.42)).frame(width: 6, height: 6)
                Text(verbatim: title).lineLimit(1)
                Spacer()
            }.padding(10).background(.primary.opacity(selected ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var smartSelect: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ZunFox(size: 38, mood: foxMood).foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(text("Hi! I’m ZUN.", "Привет! Я ZUN.")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text(text("Smart Select · Let’s choose a model", "Smart Select · Подберём модель под ваш Mac")).font(.callout)
                    }
                    Spacer()
                    if !noModels { Button(text("Back to chat", "К чату")) { smartOpen = false } }
                }
                Picker(text("Task", "Задача"), selection: $goal) {
                    ForEach(SmartSelect.Goal.allCases, id: \.self) { Text($0.title).tag($0) }
                }.disabled(catalog.progress != nil)
                modePicker
                if let info = snapshot {
                    smartResources(info)
                    smartTransfer
                    smartChoices(info)
                } else { ProgressView(text("Checking this Mac…", "Проверка Mac…")) }
                HStack {
                    Button { smartOpen = false; catalog.libraryOpen = true } label: {
                        Label(text("Choose manually", "Выбрать вручную"), systemImage: "books.vertical")
                    }
                    Spacer()
                    Button(text("Refresh estimate", "Обновить оценку")) {
                        refreshSmartSelect()
                    }
                }
            }.frame(maxWidth: 660, alignment: .leading).padding(24).frame(maxWidth: .infinity)
        }.task(id: catalog.root) { refreshSmartSelect() }
            .onChange(of: goal) { refreshSmartSelect() }
            .onChange(of: mode) { refreshSmartSelect() }
    }

    @ViewBuilder private func smartResources(_ info: SmartSelect) -> some View {
        let gpu = info.gpuCores.map { " · GPU × \($0)" } ?? ""
        let available = info.available.map(memory) ?? "—"
        let disk = info.disk.map(memory) ?? "—"
        Text("\(info.chip)\(gpu) · RAM \(memory(info.ram))").font(.headline)
        Text(verbatim: "\(text("Available", "Свободно")) · RAM \(available) · \(text("Disk", "Диск")) \(disk)")
            .foregroundStyle(.secondary)
        Text(text("Download from Hugging Face, then ask a question to start. Larger models need more memory.",
                  "Скачайте модель с Hugging Face и задайте вопрос для запуска. Чем крупнее модель, тем больше памяти ей нужно."))
            .font(.callout)
        DisclosureGroup(text("How we choose", "Как устроен подбор")) {
            Text(text("All six Qwen3 options are multilingual. Code and reasoning favor larger models. Documents leave more room for other apps. This is an estimate, not a speed test. Chat context: 4096 tokens. No tools are run.",
                      "Все шесть Qwen3 многоязычные. Для кода и рассуждений приоритет у крупных моделей, для документов оставляем больше памяти другим программам. Это оценка, не замер скорости. Контекст — 4096 токенов. Инструменты не запускаются."))
                .font(.callout).foregroundStyle(.secondary)
        }
        if GGUFModel.executable == nil {
            Label(text("Also downloads llama.cpp b13521 from GitHub (~18 MB)",
                       "Также скачается llama.cpp b13521 с GitHub (~18 МБ)"), systemImage: "arrow.down.circle")
        }
    }

    @ViewBuilder private func smartChoices(_ info: SmartSelect) -> some View {
        let best = info.options.first(where: \.fits)?.id
        if best == nil {
            Label(text("No match right now. Free resources and refresh or choose manually.",
                       "Сейчас нет подходящей модели. Освободите ресурсы и обновите оценку или выберите вручную."),
                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        }
        ForEach(info.options) { option in smartCard(option, recommended: option.id == best) }
    }

    private var modePicker: some View {
        Picker(text("Mode", "Режим"), selection: $mode) {
            ForEach(SmartSelect.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
        }.disabled(catalog.progress != nil)
    }

    private func refreshSmartSelect() {
        snapshot = SmartSelect.snapshot(root: catalog.root, installed: catalog.ggufs, goal: goal, mode: mode)
    }

    private func smartCard(_ option: SmartSelect.Option, recommended: Bool) -> some View {
        let variant = option.variant
        let existing = variant.installed(in: catalog.ggufs)
        let action = existing == nil ? text("Download", "Скачать") :
            GGUFModel.executable == nil ? text("Prepare", "Подготовить") : text("Select", "Выбрать")
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                if recommended {
                    Label(text("Recommended", "Рекомендуем"), systemImage: "star.fill")
                        .font(.caption.bold()).foregroundStyle(.orange)
                }
                Text(expert ? option.title : option.title.split(separator: "-").prefix(2).joined(separator: " ")).font(.headline)
                Text(option.purpose)
                Text(existing == nil ? memory(variant.asset.size) : text("Installed", "Установлено"))
                    .font(.caption).foregroundStyle(.secondary)
                if expert {
                    Text("GGUF · RAM ≈ \(memory(GGUFModel.budget(variant.asset.size))) · \(variant.revision.prefix(8))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let reason = option.reason { Text(reason).font(.callout) }
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(action) {
                guard canChoose else { return }
                let current = SmartSelect.snapshot(root: catalog.root, installed: catalog.ggufs, keeping: option.id, goal: goal, mode: mode)
                snapshot = current
                guard current.options.contains(where: { $0.id == option.id && $0.fits }) else { return }
                catalog.installRecommended(variant)
            }.accessibilityLabel("\(action) · \(option.title)")
                .disabled(!option.fits || catalog.busy || catalog.preparingRuntime ||
                          catalog.progress != nil || catalog.hasPausedTransfer || catalog.root == nil)
        }.padding(14).background(recommended ? Color.orange.opacity(0.09) : panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(recommended ? Color.orange : .primary.opacity(0.1)))
    }

    @ViewBuilder private var smartTransfer: some View {
        ModelTransfer(catalog: catalog, locked: runtime.child != nil || runtime.asking)
        if !catalog.downloadError.isEmpty {
            if let root = catalog.root {
                Button(text("Check models folder", "Проверить папку моделей")) {
                    NSWorkspace.shared.open(root)
                }
            }
        }
        if let message = catalog.message { Text(message).foregroundStyle(.orange) }
    }

    private var foxMood: ZunFox.Mood {
        if runtime.cooling { return .cooling }
        if !runtime.problem.isEmpty { return .attention }
        if runtime.asking || catalog.progress != nil { return .working }
        return runtime.ready ? .ready : .idle
    }

    private var welcome: some View {
        VStack(spacing: 13) {
            ZunFox(size: 68, mood: foxMood)
            Text(text("How can I help?", "Чем могу помочь?"))
                .font(.system(size: 32, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if external {
                Label(runtime.ready ? text("Ready for your question", "Можно задать вопрос") : runtime.label,
                      systemImage: runtime.ready ? "checkmark.circle.fill" : "clock")
                    .foregroundStyle(runtime.ready ? Color.green : .secondary)
            } else if catalog.mlx {
                Text(verbatim: catalog.serverTitle).font(.headline).lineLimit(2).truncationMode(.middle)
                if let info = catalog.inspection, let parts = info.weights.shards {
                    Text("Safetensors · \(parts) × · \(memory(info.weights.fileBytes))")
                        .font(.callout).foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        if let plan = try? MLXChat.plan(inspection: info, name: catalog.serverTitle, free: estimatedFreeRAM()) {
                            Text(plan.problems.first ?? plan.summary)
                                .font(.callout)
                                .foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
            } else if let file = catalog.gguf {
                VStack(spacing: 5) {
                    Text(verbatim: file.title).font(.headline).lineLimit(2).truncationMode(.middle)
                    Text("GGUF · llama.cpp · \(memory(file.size))").font(.callout).foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        if let available = estimatedFreeRAM() {
                            let plan = file.estimate(available: available)
                            Text(plan.summary).font(.callout)
                                .foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }.padding(.horizontal, 24)
            } else if runtime.child == nil && !quickModels.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { quickChoices }
                    VStack(spacing: 8) { quickChoices }
                }
                .animation(motion, value: catalog.selection)
                .animation(motion, value: catalog.serverMode)
                if runtime.helper != nil, let local = catalog.localModel {
                    Label(text("Selected: \(catalog.localTitle) · Built-in", "Выбрано: \(catalog.localTitle) · Встроенное ядро"),
                          systemImage: "cpu")
                        .font(.callout).foregroundStyle(.secondary)
                        .help(local)
                }
            } else if !catalog.busy && catalog.localModel == nil && runtime.child == nil {
                Button(text("Open model library", "Открыть библиотеку моделей")) { catalog.libraryOpen = true }
            }
            if canChoose && !noModels {
                Button { smartOpen = true } label: { Label(text("Help me choose", "Подобрать модель"), systemImage: "sparkles") }
                    .disabled(catalog.busy)
            }
            if runtime.child == nil {
                Button { catalog.openSearch = true; catalog.libraryOpen = true } label: {
                    Label(text("Browse and download models", "Найти и скачать модели"), systemImage: "arrow.down.circle")
                }.buttonStyle(.plain).foregroundStyle(.orange)
            }
            Label(text("Local to this Mac", "Обработка на этом Mac"), systemImage: "checkmark.shield")
                .font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(entered ? 1 : 0).offset(y: entered ? 0 : 8)
    }

    private var quickModels: [String] {
        let names = runtime.helper == nil ? [Runtime.models[0], InklingSource.folder] : Runtime.models
        return names.filter { name in catalog.models.contains { $0.name == name && $0.missing.isEmpty } }
    }

    private var quickChoices: some View {
        ForEach(quickModels, id: \.self) { name in
            let server = runtime.helper != nil
            let selected = catalog.serverMode == server && catalog.selection == name
            let title = name == Runtime.models[1] ? "Qwen4 35B A3B" :
                (name == InklingSource.folder ? "Inkling Mini M" : "Inkling Mini Q4")
            Button {
                if !selected { catalog.select(name, server: server) }
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "cube")
                        .font(.title3).foregroundStyle(selected ? Color.orange : .secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline)
                        Text(server ? "ZUN 0.1 · \(runtime.profile.capitalized)" : text("Built-in · Alpha", "Встроенное ядро · Альфа"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 16).frame(width: 210, height: 66, alignment: .leading)
                    .background(selected ? Color.orange.opacity(0.08) : panel, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14)
                        .stroke(selected ? Color.orange.opacity(0.65) : Color.primary.opacity(0.1)))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(catalog.busy)
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private var feed: some View {
        ScrollViewReader { reader in
            GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 23) {
                    ForEach(messages) { message in
                        if message.role == "user" {
                            bubble(message.content)
                            if archive == nil, runtime.ready, !runtime.asking, runtime.draft.isEmpty {
                                HStack {
                                    Spacer()
                                    Button(text("Edit as a branch", "Изменить в новой ветке")) {
                                        runtime.revise(message, again: false, catalog: catalog)
                                        focused = true
                                    }
                                    Button(text("Regenerate", "Ответить заново")) {
                                        runtime.revise(message, again: true, catalog: catalog)
                                    }
                                }.font(.caption).buttonStyle(.borderless)
                            }
                        }
                        else { reply(message.content, reasoning: message.reasoning) }
                    }
                    if busy { bubble(runtime.draft); reply(nil) }
                    if partial {
                        reply(runtime.interrupted)
                        Text(text("Incomplete reply · Not saved", "Неполный ответ · Не сохранён"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(.vertical, 16).frame(maxWidth: 770).padding(.horizontal, 30)
                    .frame(maxWidth: .infinity)
                    .background {
                        GeometryReader { content in
                            Color.clear
                                .onChange(of: content.frame(in: .named("chatFeed")).minY) { old, y in
                                    let gap = content.size.height + y - viewport.size.height
                                    if gap < 32 { followBottom = true }
                                    else if gap > 72 && y > old { followBottom = false }
                                }
                                .onChange(of: content.size.height) {
                                    if followBottom { reader.scrollTo("end", anchor: .bottom) }
                                }
                        }
                    }
            }
            .coordinateSpace(name: "chatFeed")
            .onAppear { followBottom = true; reader.scrollTo("end", anchor: .bottom) }
            .onChange(of: archive?.id) { followBottom = true; reader.scrollTo("end", anchor: .bottom) }
            .onChange(of: busy) {
                if busy { followBottom = true }
                if followBottom { withAnimation(motion) { reader.scrollTo("end", anchor: .bottom) } }
            }
            .overlay(alignment: .bottom) {
                if !followBottom {
                    icon("arrow.down", text("Latest message", "К последнему сообщению")) {
                        followBottom = true
                        withAnimation(motion) { reader.scrollTo("end", anchor: .bottom) }
                    }.background(.regularMaterial, in: Circle()).padding(8)
                }
            }
            }
        }
    }

    private func bubble(_ value: String) -> some View {
        HStack {
            Spacer(minLength: 54)
            Text(verbatim: value).textSelection(.enabled).font(.system(size: 15))
                .padding(.horizontal, 17).padding(.vertical, 11)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 19))
        }
    }

    private func reply(_ value: String?, reasoning: String = "") -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(nsImage: fox).resizable().frame(width: 24, height: 24)
                Text("ZUN").fontWeight(.semibold)
                if value == nil { Text(text("is replying", "отвечает")).foregroundStyle(.secondary) }
                Spacer()
                if let value {
                    icon("doc.on.doc", text("Copy", "Скопировать")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                } else {
                    Text(runtime.startedAt, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                    icon("stop.fill", text("Stop", "Остановить")) { runtime.cancelAnswer() }
                }
            }
            ReasoningView(content: reasoning, active: false)
            if let value { ChatMarkup(source: value).font(.system(size: 15)).lineSpacing(4) }
            else { LiveReplyView(reply: runtime.liveReply) }
        }.padding(.vertical, 6)
    }

    @ViewBuilder private var footer: some View {
        if archive != nil {
            Button(text("Back to current chat", "Вернуться в текущий чат")) {
                archive = nil
                focused = !runtime.asking && !choosing
            }.controlSize(.large).keyboardShortcut(.cancelAction)
        } else {
            VStack(spacing: 10) {
                if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).foregroundStyle(.orange) }
                if !attachmentError.isEmpty { Text(attachmentError).foregroundStyle(.orange) }
                if !runtime.problem.isEmpty {
                    HStack {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(runtime.problem).foregroundStyle(.secondary)
                        Spacer()
                        icon("xmark", text("Dismiss", "Закрыть")) { runtime.problem = "" }
                    }.font(.callout).padding(.horizontal, 8).transition(lift)
                }
                if catalog.serverMode || external { serverControls }
                composer
                HStack {
                    if external || catalog.serverMode {
                        Text(runtime.cooling ? text("Waiting for <55 °C", "Ждём охлаждения до <55 °C") :
                            text("Local · \(runtime.limit) tokens per reply", "Локально · до \(runtime.limit) токенов на ответ"))
                    } else if ended {
                        Text(text("Your next message starts a new chat", "Следующее сообщение начнёт новый чат"))
                    } else if runtime.status.state == "waiting", let chat = runtime.local {
                        Text(text("Next question: \(chat.submitted + 1)/\(LocalChat.turns) · 60 s",
                                  "Следующий вопрос: \(chat.submitted + 1)/\(LocalChat.turns) · 60 с"))
                    } else if !external && runtime.localThinking {
                        Text(text("Thinking · One question · 64 tokens", "Размышления · Один вопрос · 64 токена"))
                    } else if !external {
                        Text(text("Up to \(LocalChat.turns) questions · \(runtime.localLimit) tokens per reply",
                                  "До \(LocalChat.turns) вопросов · \(runtime.localLimit) токенов на ответ"))
                    }
                    Spacer()
                    if !runtime.localNote.isEmpty || !runtime.turnMetrics.isEmpty {
                        Button(text("Details", "Подробности")) { metrics = true; inspector = true }
                    }
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8)
            }
        }
    }

    private var serverControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if external && !runtime.ready { ProgressView().controlSize(.small) }
                else { Circle().fill(runtime.ready ? Color.green : .secondary).frame(width: 7, height: 7) }
                Text(catalog.mlx ? "MLX · β" : catalog.gguf == nil ? "ZUN 0.1 · \(runtime.profile.capitalized)" : "llama.cpp · GGUF")
                    .fontWeight(.medium).lineLimit(1)
                Spacer()
                if runtime.pendingQuestion != nil {
                    Text(runtime.label).foregroundStyle(.secondary)
                    Button(text("Cancel launch", "Отменить запуск")) { runtime.stop() }
                } else if external {
                    Text(runtime.label).foregroundStyle(.secondary)
                } else if catalog.gguf != nil && GGUFModel.executable == nil {
                    Text(text("Install llama-server b13521", "Установите llama-server b13521"))
                } else if catalog.mlx && MLXChat.executable == nil {
                    Text(text("Compatible MLX runtime missing.", "Нет совместимого движка MLX."))
                } else if !catalog.mlx && catalog.gguf == nil && runtime.helper == nil {
                    Button(text("Connect ZUN 0.1…", "Подключить ZUN 0.1…")) { runtime.chooseRuntime() }
                } else {
                    Button(catalog.mlx ? text("Check MLX", "Проверить MLX") : text("Check memory", "Проверить память")) {
                        runtime.start(catalog, checkOnly: true)
                    }
                        .disabled(!runtime.canStart(catalog))
                    Button { runtime.start(catalog) } label: {
                        Label(text("Start model", "Запустить модель"), systemImage: "play.fill")
                    }.buttonStyle(.borderedProminent).disabled(!runtime.canStart(catalog))
                }
            }
            if !runtime.serverNote.isEmpty && !external {
                Text(runtime.serverNote).font(.caption).foregroundStyle(.secondary)
            }
            if !external && (expert || runtime.stableSwap) && (runtime.helper != nil || catalog.gguf != nil || catalog.mlx) {
                Toggle(text("Stable swap · up to 512 MiB", "Swap без роста · до 512 МиБ"), isOn: $runtime.stableSwap)
                    .toggleStyle(.checkbox).font(.caption).foregroundStyle(.secondary)
            }
            if let message = catalog.message { Text(message).font(.caption).foregroundStyle(.orange) }
        }.font(.callout).padding(.horizontal, 8)
    }

    @ViewBuilder private var modelChoices: some View {
        if !catalog.indexed.isEmpty {
            Section("Safetensors · MLX β") {
                ForEach(catalog.indexed, id: \.self) { name in
                    Button(name) { catalog.select(name) }.disabled(runtime.child != nil || catalog.busy)
                }
            }
        }
        if !catalog.ggufs.isEmpty {
            Section("GGUF · llama.cpp") {
                ForEach(catalog.ggufs) { file in
                    Button(file.title) { catalog.selectGGUF(file) }.disabled(runtime.child != nil || catalog.busy)
                }
            }
        }
        Section(text("Local server · ZUN 0.1", "Локальный сервер · ZUN 0.1")) {
            ForEach(Runtime.models.reversed(), id: \.self) { name in
                if catalog.models.contains(where: { $0.name == name && $0.missing.isEmpty }) {
                    Button(name == Runtime.models[1] ? "Qwen4 35B A3B · Uncensored" : "Inkling Mini · ZUN Q4") {
                        catalog.select(name, server: true)
                    }.disabled(runtime.child != nil || catalog.busy)
                }
            }
        }
        Section(text("Built-in · Alpha", "Встроенное ядро · Альфа")) {
            ForEach([Runtime.models[0], InklingSource.folder], id: \.self) { name in
                if catalog.models.contains(where: { $0.name == name && $0.missing.isEmpty }) {
                    Button(name == InklingSource.folder ? "Inkling Mini · M" : "Inkling Mini · ZUN Q4") {
                        catalog.select(name)
                    }.disabled(runtime.child != nil || catalog.busy)
                }
            }
        }
    }

    private func submit() {
        guard canSend else { return }
        if ended { search = ""; focused = true }
        runtime.submitDraft(catalog)
    }

    private var sendTitle: String {
        if runtime.asking { return text("Stop", "Остановить") }
        if catalog.serverMode && !external { return text("Start and send", "Запустить и отправить") }
        return text("Send", "Отправить")
    }

    private func attach(_ url: URL) {
        guard !runtime.asking, runtime.pendingQuestion == nil, attachment.isEmpty else { return }
        attachmentError = ""
        do { attachment = try ChatStorage.readText(url) }
        catch {
            attachmentError = text("Choose a local UTF-8 file up to 8 KiB: TXT, MD, CSV, Swift, Rust or Python.",
                                   "Выберите локальный файл UTF-8 до 8 КиБ: TXT, MD, CSV, Swift, Rust или Python.")
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 13) {
            TextField(catalog.serverMode && !external
                      ? text("Enter a question and press Return to start the model…", "Напишите вопрос и нажмите Enter для запуска модели…")
                      : text("Message ZUN…", "Напишите сообщение…"),
                      text: busy ? .constant("") : $runtime.draft, axis: .vertical)
                .lineLimit(1...5).textFieldStyle(.plain).font(.system(size: 15))
                .focused($focused).disabled(runtime.asking || runtime.pendingQuestion != nil)
                .dropDestination(for: URL.self) { urls, _ in
                    guard urls.count == 1, let url = urls.first, url.isFileURL else { return false }
                    attach(url)
                    return true
                }
                .onKeyPress(.return, phases: .down) { key in
                    if (external || catalog.serverMode) && key.modifiers.contains(.shift) { return .ignored }
                    submit()
                    return .handled
                }.padding(.horizontal, 6).padding(.top, 5)
            HStack(spacing: 9) {
                icon("slider.horizontal.3", text("Parameters", "Параметры")) { inspector.toggle() }
                icon("paperclip", text("Insert text file", "Вставить текстовый файл")) {
                    let picker = NSOpenPanel()
                    if picker.runModal() == .OK, let url = picker.url { attach(url) }
                }.disabled(runtime.asking || runtime.pendingQuestion != nil)
                icon("mic", text("macOS Dictation", "Диктовка macOS")) {
                    focused = true
                    DispatchQueue.main.async {
                        if !NSApp.sendAction(NSSelectorFromString("startDictation:"), to: nil, from: nil) {
                            voiceHelp = true
                        }
                    }
                }.popover(isPresented: $voiceHelp) {
                    Text(text("Use the Dictation key in the message field. Dictation is managed by macOS in Keyboard settings.",
                              "В поле сообщения нажмите клавишу диктовки. Она настраивается в macOS → Клавиатура → Диктовка."))
                        .padding().frame(width: 265)
                }.disabled(runtime.asking || runtime.pendingQuestion != nil)
                if expert && !catalog.serverMode && !external && runtime.local == nil && !ended {
                    icon("checkmark.shield", text("Check without GPU", "Проверить без GPU")) {
                        metrics = true
                        inspector = true
                        runtime.sendLocal(catalog, check: true)
                    }.disabled(!canSend)
                }
                Spacer(minLength: 0)
                if catalog.busy || runtime.local?.checking == true { ProgressView().controlSize(.small) }
                Menu {
                    modelChoices
                    Button(text("Models & profiles…", "Модели и профили…")) { catalog.libraryOpen = true }
                    if !catalog.serverMode && !runtime.personas.isEmpty {
                        Divider()
                        Button(text("Default", "По умолчанию")) { runtime.apply(nil) }.disabled(runtime.child != nil)
                        ForEach(runtime.personas) { profile in
                            Button(profile.name) { runtime.apply(profile) }
                                .disabled(runtime.child != nil || (profile.lora != nil && !catalog.canAdapt))
                        }
                    }
                    Divider()
                    Button(text("Model library…", "Библиотека моделей…")) { show(.models) }
                    Button(text("External server…", "Внешний сервер…")) { show(.server) }
                } label: {
                    Label(model, systemImage: "cube").lineLimit(1).truncationMode(.middle)
                }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 205)
                if catalog.gguf?.museGlimmer == true {
                    Menu {
                        Picker(text("Reasoning", "Рассуждения"), selection: $runtime.museEffort) {
                            Text(text("Low", "Низкий")).tag("low")
                            Text(text("Medium", "Средний")).tag("medium")
                            Text(text("High", "Высокий")).tag("high")
                            Text(text("Extra high", "Максимальный")).tag("xhigh")
                        }
                    } label: { Image(systemName: "brain") }
                    .menuStyle(.borderlessButton).fixedSize().disabled(runtime.asking)
                } else if (external || catalog.serverMode) && catalog.gguf == nil && !catalog.mlx {
                    Menu {
                        Picker(text("Reasoning", "Рассуждения"), selection: $runtime.effort) {
                            Text(text("Auto", "Авто")).tag("default")
                            Text(text("Off", "Выкл.")).tag("disabled")
                            Text(text("Low", "Низкий")).tag("low")
                            Text(text("Medium", "Средний")).tag("medium")
                            Text(text("High", "Высокий")).tag("high")
                        }
                    } label: { Image(systemName: "brain") }
                    .menuStyle(.borderlessButton).fixedSize().disabled(runtime.asking)
                }
                Button {
                    if runtime.asking { runtime.cancelAnswer() } else { submit() }
                } label: {
                    Image(systemName: runtime.asking ? "stop.fill" : "arrow.up")
                        .contentTransition(reducedMotion ? .identity : .symbolEffect(.replace))
                        .font(.system(size: 16, weight: .semibold)).frame(width: 34, height: 34)
                        .foregroundStyle(runtime.asking ? Color.red : (canSend ? .white : .secondary))
                        .background(canSend ? Color.orange : Color.primary.opacity(0.075), in: Circle())
                }.buttonStyle(.plain).disabled(!runtime.asking && !canSend)
                    .accessibilityLabel(sendTitle)
                    .help(sendTitle)
            }
        }.padding(14).background {
            RoundedRectangle(cornerRadius: 22).fill(scheme == .dark ? Color(white: 0.145) : .white)
                .shadow(color: .black.opacity(0.07), radius: 10, y: 3)
        }
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(focused ? Color.orange.opacity(0.75) : Color.primary.opacity(0.16)))
            .animation(motion, value: focused)
            .animation(motion, value: canSend)
            .animation(motion, value: runtime.asking)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("", selection: $metrics) {
                    Text(text("Profile", "Профиль")).tag(false)
                    Text(text("Chat", "Чат")).tag(true)
                }.labelsHidden().pickerStyle(.segmented)
                icon("sidebar.right", text("Hide", "Скрыть")) { inspector = false }
            }
            Divider()
            if metrics {
                Text(text("Current session", "Текущая сессия")).font(.headline)
                LabeledContent(text("Requests", "Запросы"), value: "\(runtime.session.requests)")
                LabeledContent(text("Input tokens", "Входные токены"), value: "\(runtime.session.prompt)")
                LabeledContent(text("Output tokens", "Выходные токены"), value: "\(runtime.session.generated)")
                if !runtime.localNote.isEmpty { Text(runtime.localNote).textSelection(.enabled) }
                if !runtime.turnMetrics.isEmpty {
                    Divider()
                    Text(text("Last answer", "Последний ответ")).font(.headline)
                    ForEach(runtime.turnMetrics) { row in
                        LabeledContent(row.label) { Text(row.value).monospacedDigit() }
                    }
                }
            } else {
                Label(model, systemImage: "cube").font(.headline)
                if external || catalog.serverMode {
                    if catalog.mlx {
                        Text(text("MLX · 4K · local process", "MLX · 4K · локальный процесс"))
                    } else if catalog.gguf != nil {
                        Text(text("llama.cpp · 4K · estimated RAM: file + 5 GiB",
                                  "llama.cpp · 4K · оценка памяти: файл + 5 ГиБ"))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker(text("Mode", "Режим"), selection: $runtime.profile) {
                            ForEach(Runtime.profiles, id: \.self) { Text($0.capitalized).tag($0) }
                        }.disabled(runtime.child != nil)
                    }
                    Toggle(text("Stable swap", "Swap без роста"), isOn: $runtime.stableSwap)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                    Text(text("Until ZUN quits. Up to 512 MiB, stop on any increase.",
                              "До выхода из ZUN. До 512 МиБ, остановка при любом росте."))
                        .font(.caption).foregroundStyle(.secondary)
                    Stepper(text("Tokens: ", "Токены: ") + "\(runtime.limit)", value: $runtime.limit,
                            in: 64...1024, step: 64).disabled(runtime.asking)
                    Button(text("Server settings…", "Настройки сервера…")) { show(.server) }
                } else {
                    Toggle(text("Paired prefill · beta", "Парный ввод · бета"), isOn: $runtime.paired)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                        .help(text("Process two known input tokens per router wait.",
                                   "Обрабатывать по два входных токена за одно ожидание маршрутизатора."))
                    Toggle(text("Thinking · beta", "Размышления · бета"), isOn: $runtime.localThinking)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                    if runtime.localThinking {
                        Text(text("One question. 64 tokens shared by reasoning, answer and markers.",
                                  "Один вопрос. 64 токена на размышления, ответ и маркеры вместе."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else { VStack(alignment: .leading, spacing: 6) {
                        Text(text("Reply limit · tokens", "Лимит ответа · токены"))
                        Picker(text("Reply limit", "Лимит ответа"), selection: $runtime.localLimit) {
                            ForEach([8, 16, 32, 64], id: \.self) { Text("\($0)").tag($0) }
                        }.labelsHidden().pickerStyle(.segmented).disabled(runtime.child != nil)
                        Text(text("Includes end markers.", "Включая маркеры конца ответа."))
                            .font(.caption).foregroundStyle(.secondary)
                    } }
                    Toggle(text("Stable swap", "Swap без роста"), isOn: $runtime.stableSwap)
                        .toggleStyle(.switch).disabled(runtime.child != nil)
                    Text(text("Until ZUN quits. Up to 512 MiB after five stable readings. Any increase stops generation.",
                              "До выхода из ZUN. До 512 МиБ после пяти стабильных замеров. Любой рост остановит генерацию."))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(text("Check without GPU", "Проверить без GPU")) {
                        metrics = true
                        runtime.sendLocal(catalog, check: true)
                    }.disabled(!canSend || ended || runtime.local != nil || archive != nil)
                }
            }
            Spacer()
            Button(text("ZUN settings…", "Настройки ZUN…")) { show(.status) }.buttonStyle(.link)
        }.padding(18).padding(.top, 20)
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker(text("Theme", "Тема"), selection: $theme) {
                Text(text("System", "Системная")).tag("system")
                Text(text("Light", "Светлая")).tag("light")
                Text(text("Dark", "Тёмная")).tag("dark")
            }
            Divider()
            Text(text("Chat history", "История чатов")).font(.headline)
            Toggle(text("Save chats on this Mac", "Сохранять на этом Mac"),
                   isOn: Binding(get: { runtime.storesHistory }, set: { enabled in
                       if enabled { confirmStorage = true } else { runtime.storeHistory(false) }
                   }))
                .alert(text("Save all chats?", "Сохранить все чаты?"), isPresented: $confirmStorage) {
                    Button(text("Save", "Сохранить")) { runtime.storeHistory(true) }
                    Button(text("Cancel", "Отменить"), role: .cancel) {}
                } message: {
                    Text(text("Includes imported chats and conversations from this session while saving was off. Plain text, not encrypted.",
                              "Включая импорт и разговоры этой сессии, когда запись была выключена. Данные не шифруются."))
                }
            Text(text("Includes imports, not reasoning. Plain JSON, up to 8 MiB. Turning off stops saving but keeps the file.",
                      "Включая импорт, без размышлений. Обычный JSON до 8 МиБ. Отключение не удаляет файл."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).foregroundStyle(.orange) }
            if runtime.storesHistory {
                Button(text("Show folder", "Показать папку")) { NSWorkspace.shared.open(ChatStorage.folder) }
            }
            Button { transfer(importing: false) } label: {
                Label(text("Export chats…", "Экспорт чатов…"), systemImage: "square.and.arrow.up")
            }.disabled(runtime.history.isEmpty && runtime.messages.isEmpty)
            Button { transfer(importing: true) } label: {
                Label(text("Import chats…", "Импорт чатов…"), systemImage: "square.and.arrow.down")
            }
            if !transferError.isEmpty { Text(transferError).foregroundStyle(.orange) }
            Divider()
            Toggle(text("Expert controls", "Экспертные настройки"), isOn: $expert)
            modePicker
            Text(text("Applied on selection and next GGUF launch. Auto prefers Eco on battery or when warm.",
                      "При подборе и следующем запуске GGUF. Авто выбирает экономию на батарее или при нагреве."))
                .font(.caption).foregroundStyle(.secondary)
            Picker(text("Unload idle GGUF / MLX", "Выгрузить GGUF / MLX при простое"), selection: $idle) {
                Text(text("Never", "Никогда")).tag(0)
                ForEach([5, 15, 30, 60], id: \.self) { n in Text("\(n) " + text("min", "мин")).tag(n) }
            }
        }.padding(.horizontal, 22).padding(.bottom, 28).frame(maxWidth: 590, alignment: .leading)
    }

    private func transfer(importing: Bool) {
        transferError = ""
        do {
            if importing {
                let picker = NSOpenPanel()
                picker.allowedContentTypes = [.json]
                guard picker.runModal() == .OK, let url = picker.url else { return }
                let data = try ChatStorage.readFile(url, limit: ChatStorage.maximum)
                let records = try JSONDecoder().decode([ChatRecord].self, from: data)
                guard !records.isEmpty, records.allSatisfy({ item in
                    !item.messages.isEmpty && item.messages.allSatisfy { ["user", "assistant"].contains($0.role) }
                }) else { throw CocoaError(.fileReadCorruptFile) }
                _ = try ChatStorage.encode(records + runtime.exportable)
                runtime.history.insert(contentsOf: records, at: 0)
                archive = records.first
                sidebar = true
                search = ""
                show(.chat)
            } else {
                let picker = NSSavePanel()
                picker.allowedContentTypes = [.json]
                picker.nameFieldStringValue = "ZUN Chats.json"
                guard picker.runModal() == .OK, let url = picker.url else { return }
                try JSONEncoder().encode(runtime.exportable).write(to: url, options: .atomic)
            }
        } catch { transferError = error.localizedDescription }
    }
}

private struct ChatIconStyle: ButtonStyle {
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(hovered ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 9))
            .scaleEffect(reduced ? 1 : (configuration.isPressed ? (compact ? 0.98 : 0.90) : (hovered && !compact ? 1.06 : 1)))
            .animation(reduced ? nil : .smooth(duration: 0.16), value: hovered)
            .animation(reduced ? nil : .smooth(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}
