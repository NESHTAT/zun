import SwiftUI
import UniformTypeIdentifiers

@MainActor
func workspaceWindow(_ host: NSHostingController<ChatWindow>) -> NSWindow {
    // Let the user, not the current SwiftUI page's ideal size, size the window.
    host.sizingOptions = []
    let window = NSWindow(contentViewController: host)
    window.title = "ZUN"
    window.titleVisibility = .hidden
    window.styleMask.insert(.fullSizeContentView)
    window.titlebarAppearsTransparent = true
    window.contentMinSize = NSSize(width: 820, height: 540)
    window.isReleasedWhenClosed = false
    return window
}

struct ChatWindow: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ObservedObject var route: Route
    let show: (Page) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @AppStorage("appearance") private var theme = "system"
    @AppStorage("browserChatHistory") private var browserHistory = false
    @ViewState private var sidebar = true
    @ViewState private var inspector = false
    @ViewState private var metrics = false
    @ViewState private var search = ""
    @ViewState private var archive: ChatRecord?
    @ViewState private var transferError = ""
    @ViewState private var entered = false
    @ViewState private var followBottom = true
    @ViewState private var smartOpen = false
    @ViewState private var alternativesOpen = false
    @ViewState private var estimateOpen = false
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

    private var surface: Color {
        scheme == .dark ? Color(red: 0.112, green: 0.116, blue: 0.121) : Color(red: 1, green: 0.998, blue: 0.99)
    }
    private var panel: Color { scheme == .dark ? Color(white: 0.092) : Color(red: 0.968, green: 0.966, blue: 0.955) }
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
    private var firstRun: Bool {
        choosing && noModels && runtime.history.isEmpty && !expert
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
            let left = !firstRun && sidebar && (!inspector || geo.size.width >= 1050)
            HStack(spacing: 0) {
                if left {
                    history.frame(width: 224).background(panel)
                        .overlay(alignment: .trailing) { Divider().opacity(0.45) }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                VStack(spacing: 0) {
                    toolbar(left: left)
                    if choosing {
                        smartSelect(minHeight: firstRun ? max(0, geo.size.height - 60) : 0).transition(lift)
                    } else {
                        if empty {
                            Spacer(minLength: 0)
                            welcome.padding(.horizontal, 24).padding(.bottom, 22).transition(lift)
                        } else { feed.transition(lift) }
                        footer.frame(maxWidth: empty ? 660 : 730).padding(.horizontal, 26)
                            .padding(.bottom, empty && geo.size.height > 620 ? 64 : 20)
                            .opacity(entered ? 1 : 0).offset(y: entered || reducedMotion ? 0 : 4)
                        if empty { Spacer(minLength: 0) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(surface)
                if inspector && !firstRun {
                    ScrollView { details }.frame(width: 268).background(panel).overlay(alignment: .leading) { Divider() }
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
        #if ZUN_WORKSPACE_TEST
        .onChange(of: catalog.previewProfile) { inspector = catalog.previewProfile }
        #endif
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
                .frame(width: 30, height: 30).contentShape(Circle())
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
            if !left && !firstRun {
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
                Menu {
                    Group { modelChoices }
                        .disabled(runtime.child != nil || runtime.asking || catalog.busy || catalog.progress != nil)
                    if !catalog.serverMode && !runtime.personas.isEmpty {
                        Section(text("Profiles", "Профили")) {
                            Button(text("Default", "По умолчанию")) { runtime.apply(nil) }
                            ForEach(runtime.personas) { profile in
                                Button(profile.name) { runtime.apply(profile) }
                                    .disabled(profile.lora != nil && !catalog.canAdapt)
                            }
                        }.disabled(runtime.child != nil || runtime.asking)
                    }
                    Divider()
                    if canChoose && !noModels {
                        Button(text("Help me choose", "Подобрать модель")) { smartOpen = true }.disabled(catalog.busy)
                    }
                    Button(text("Models & profiles…", "Модели и профили…")) { catalog.libraryOpen = true }
                    Button(text("Find and download…", "Найти и скачать…")) {
                        catalog.openSearch = true
                        catalog.libraryOpen = true
                    }
                    if expert {
                        Button(text("Model details…", "Сведения о моделях…")) { show(.models) }
                        Button(text("External server…", "Внешний сервер…")) { show(.server) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(model).font(.headline).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.caption.bold()).accessibilityHidden(true)
                    }.foregroundStyle(.primary)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.primary)
                    .frame(maxWidth: 245, alignment: .leading).fixedSize().help(model)
            }
            Spacer(minLength: 0)
            if !firstRun, let progress = catalog.progress {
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
            } else if !firstRun && (catalog.hasPausedTransfer || !catalog.downloadError.isEmpty) {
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
            if !firstRun {
                icon("slider.horizontal.3", text("Chat parameters", "Параметры чата")) { inspector.toggle() }
            }
            if !left { icon("gearshape", text("Settings", "Настройки")) { show(.preferences) } }
        }.padding(.horizontal, 18).frame(height: 60)
    }

    private func shortcut(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
                Text(title)
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).frame(height: 35).contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true))
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                ZunFox(size: 28, mood: foxMood).foregroundStyle(.orange)
                Text("ZUN").font(.system(size: 18, weight: .semibold))
                Spacer()
                icon("sidebar.left", text("Hide chats", "Скрыть чаты")) { sidebar = false }
            }.padding(.top, 38).padding(.bottom, 12).padding(.leading, 4)
            shortcut(text("New chat", "Новый чат"), "square.and.pencil", action: fresh)
                .keyboardShortcut("n").help(text("New chat", "Новый чат") + " · ⌘N")
            HStack(spacing: 10) {
                Button { searchingChats = true } label: {
                    Image(systemName: "magnifyingglass").frame(width: 18, height: 28)
                }.buttonStyle(.plain).keyboardShortcut("k")
                    .accessibilityLabel(text("Search chats", "Поиск чатов"))
                TextField(text("Search", "Поиск"), text: $search).textFieldStyle(.plain)
                    .accessibilityLabel(text("Search chats", "Поиск чатов"))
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
            }.padding(.horizontal, 9).frame(height: 35)
                .background(surface.opacity(searchingChats || !search.isEmpty ? 1 : 0), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.orange.opacity(searchingChats ? 0.8 : 0)))
            VStack(spacing: 1) {
                shortcut(Page.models.title, Page.models.symbol) { catalog.libraryOpen = true }
                if expert {
                    shortcut(Page.network.title, Page.network.symbol) { show(.network) }
                    shortcut(text("Workshop", "Мастерская"), "slider.horizontal.3") {
                        catalog.openWorkshop = true
                        catalog.libraryOpen = true
                    }
                }
            }
            if !runtime.history.isEmpty || !runtime.messages.isEmpty {
                Text(text("Chats", "Чаты")).font(.caption).foregroundStyle(.secondary)
                    .padding(.leading, 10).padding(.top, 20).padding(.bottom, 5)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    let results = runtime.history.filter { $0.matches(search) }
                    if !search.isEmpty && results.isEmpty && (runtime.messages.isEmpty || !matches(runtime.messages)) {
                        Text(text("No matching chats", "Чаты не найдены"))
                            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 10)
                    }
                    if let title = runtime.messages.first?.content, matches(runtime.messages) {
                        row(title, selected: archive == nil) { archive = nil; focused = !runtime.asking }
                    }
                    ForEach(results.filter(\.isPinned)) { item in
                        ArchivedChatRow(runtime: runtime, item: item, selection: $archive)
                    }
                    ForEach(results.filter { !$0.isPinned }) { item in
                        ArchivedChatRow(runtime: runtime, item: item, selection: $archive)
                    }
                }
            }
            if !expert && !runtime.messages.isEmpty && !runtime.storesHistory {
                Button { show(.preferences) } label: {
                    Label(text("Chats aren’t saved on quit", "Чаты не сохраняются при выходе"), systemImage: "clock.badge.questionmark")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .padding(9)
                }.buttonStyle(ChatIconStyle(compact: true)).help(text("Chat settings", "Настройки чата"))
            }
            HStack {
                shortcut(text("Settings", "Настройки"), "gearshape") { show(.preferences) }
                if expert { icon(Page.status.symbol, Page.status.title) { show(.status) } }
                Menu {
                    Picker(text("Theme", "Тема"), selection: $theme) {
                        Text(text("Light", "Светлая")).tag("light")
                        Text(text("Dark", "Тёмная")).tag("dark")
                        Text(text("System", "Системная")).tag("system")
                    }
                } label: { Image(systemName: "circle.lefthalf.filled").frame(width: 28, height: 28) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).fixedSize()
                    .accessibilityLabel(text("Theme", "Тема")).help(text("Theme", "Тема"))
            }.padding(.trailing, 8).padding(.bottom, 14)
        }.padding(.horizontal, 14)
    }

    private func matches(_ turns: [Message]) -> Bool {
        search.isEmpty || turns.contains { $0.content.localizedCaseInsensitiveContains(search) }
    }

    private func row(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(verbatim: title).lineLimit(1)
                Spacer()
            }.padding(10).background(.primary.opacity(selected ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(ChatIconStyle(compact: true)).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func smartSelect(minHeight: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let transferring = catalog.progress != nil || catalog.hasPausedTransfer
                if firstRun {
                    introduction(transferring: transferring)
                } else {
                    HStack {
                        ZunFox(size: 34, mood: foxMood).foregroundStyle(.orange)
                        Text(text("Choose a model", "Подберём модель"))
                            .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if snapshot?.options.contains(where: \.fits) == true {
                            icon("arrow.clockwise", text("Refresh estimate", "Обновить оценку")) { refreshSmartSelect() }
                        }
                        if !noModels { Button(text("Back to chat", "В чат")) { smartOpen = false }.keyboardShortcut(.cancelAction) }
                    }
                }
                if let info = snapshot {
                    if !firstRun || (alternativesOpen && !transferring) {
                        HStack(spacing: 16) {
                            Picker(text("Task", "Задача"), selection: $goal) {
                                ForEach(SmartSelect.Goal.allCases, id: \.self) { Text($0.title).tag($0) }
                            }.disabled(transferring)
                            modePicker
                            if firstRun && info.options.contains(where: \.fits) {
                                icon("arrow.clockwise", text("Refresh estimate", "Обновить оценку")) { refreshSmartSelect() }
                            }
                        }
                    }
                    smartTransfer
                    if firstRun && transferring {
                        if !catalog.hasPausedTransfer {
                            Label(text("You can close this window. Follow progress in the fox menu.",
                                       "Окно можно закрыть. Прогресс виден в меню лисёнка."), systemImage: "menubar.rectangle")
                            .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        VStack(spacing: 6) { smartChoices(info) }
                        if !firstRun || estimateOpen || alternativesOpen {
                            Text(GGUFModel.executable == nil
                             ? text("Models from Hugging Face · GGUF also needs llama.cpp from GitHub (~18 MB)",
                                    "Модели с Hugging Face · для GGUF нужен llama.cpp с GitHub (ещё около 18 МБ)")
                             : text("Model source: Hugging Face", "Источник модели: Hugging Face"))
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        smartResources(info)
                    }
                } else { ProgressView(text("Checking this Mac…", "Проверка Mac…")) }
            }.frame(maxWidth: firstRun ? 530 : 640, alignment: .leading).padding(.horizontal, 24)
                .padding(.bottom, 24).frame(maxWidth: .infinity)
                .frame(minHeight: minHeight)
        }.task(id: catalog.root) { refreshSmartSelect() }
            .onChange(of: goal) { refreshSmartSelect() }
            .onChange(of: mode) { refreshSmartSelect() }
    }

    private func introduction(transferring: Bool) -> some View {
        let paused = catalog.hasPausedTransfer
        let failed = !catalog.downloadError.isEmpty
        let title = failed ? text("Download interrupted", "Загрузка прервалась") :
            paused ? text("Download paused", "Загрузка на паузе") :
            transferring ? text("Getting your chat ready", "Готовим чат") :
            text("Welcome to ZUN", "Добро пожаловать в ZUN")
        let detail = failed ? text("Review the message below, then try again.", "Проверьте причину ниже и повторите попытку.") :
            paused ? text("Resume when you’re ready.", "Продолжите загрузку, когда будет удобно.") :
            transferring ? text("Chat opens automatically when the files are ready.", "Когда файлы будут готовы, чат откроется сам.") :
            text("Download a model once. Then ask questions, write and plan offline on this Mac.",
                 "Скачайте модель один раз. Потом можно задавать вопросы, писать и строить планы без интернета.")
        return VStack(spacing: 10) {
            ZunFox(size: 54, mood: foxMood).foregroundStyle(.orange)
            Text(title).font(.system(size: 26, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text(detail).font(.system(size: 14)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineSpacing(3).frame(maxWidth: 405).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity).padding(.bottom, 8)
    }

    @ViewBuilder private func smartResources(_ info: SmartSelect) -> some View {
        let gpu = info.gpuCores.map { " · GPU × \($0)" } ?? ""
        let available = info.available.map(memory) ?? "—"
        let disk = info.disk.map(memory) ?? "—"
        HStack {
            Button { withAnimation(motion) { estimateOpen.toggle() } } label: {
                Label(text("How we choose", "Как выбираем модель"), systemImage: estimateOpen ? "chevron.down" : "chevron.right")
            }.buttonStyle(.plain).accessibilityValue(estimateOpen ? text("Expanded", "Раскрыто") : text("Collapsed", "Свёрнуто"))
            Spacer()
            Button { smartOpen = false; catalog.libraryOpen = true } label: {
                Label(text("Model library", "Библиотека моделей"), systemImage: "books.vertical")
            }.buttonStyle(.plain)
        }.font(.callout).foregroundStyle(.secondary)
        if estimateOpen {
            Text("\(info.chip)\(gpu) · RAM \(memory(info.ram))").font(.headline)
            Text(verbatim: "\(text("Available", "Свободно")) · RAM \(available) · \(text("Disk", "Диск")) \(disk)")
                .foregroundStyle(.secondary)
            Text(text("All six Qwen3 options are multilingual. Code and reasoning favor larger models. Documents leave more room for other apps. Estimates use the default 4K context. No tools are run.",
                      "Все шесть Qwen3 многоязычные. Для кода и рассуждений приоритет у крупных моделей, для документов оставляем больше памяти другим программам. Оценка для стандартного контекста 4K. Инструменты не запускаются."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func smartChoices(_ info: SmartSelect) -> some View {
        let best = info.options.first(where: \.fits)?.id
        if firstRun && !alternativesOpen, let choice = info.options.first(where: \.fits) ?? info.options.first {
            starter(choice)
        } else if best == nil && !firstRun {
            HStack {
                Label(text("No model fits right now.", "Пока нет подходящей модели."), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Spacer()
                Button(text("Refresh estimate", "Обновить оценку")) { refreshSmartSelect() }
            }.padding(.bottom, 6)
        }
        if (!firstRun || alternativesOpen), Mirai.worker != nil,
           !catalog.models.contains(where: { Mirai.names.contains($0.name) }) {
            let size = ByteCountFormatter.string(fromByteCount: Mirai.total, countStyle: .file)
            let room = (info.disk ?? 0) > Mirai.total + 2 * gib
            let available = (info.available ?? 0) >= 22 * gib
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Qwen4 35B A3B · Mirai M").font(.headline)
                    Text(text("Long conversations", "Длинные диалоги") + " · 128K · " + size)
                        .font(.callout).foregroundStyle(.secondary)
                    if !room {
                        Text(text("Free up 34 GB of disk space.", "Освободите 34 ГБ на диске."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if !available {
                        Text(text("Launch needs 22 GiB of available memory.", "Для запуска нужно 22 ГиБ свободной памяти."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(text("Download", "Скачать")) { catalog.download(mirai: true) }
                    .disabled(!room || !available || catalog.busy || catalog.root == nil ||
                              catalog.progress != nil || catalog.hasPausedTransfer)
            }.padding(.horizontal, 14).padding(.vertical, 11)
                .overlay(alignment: .bottom) { Divider().padding(.horizontal, 14) }
        }
        ForEach(info.options) { option in
            if !firstRun || alternativesOpen {
                smartCard(option, recommended: option.id == best)
            }
        }
        if firstRun && info.options.count > 1 {
            Button { withAnimation(motion) { alternativesOpen.toggle() } } label: {
                Label(alternativesOpen ? text("Back to suggestion", "К рекомендации") : text("Other options", "Другие варианты"),
                      systemImage: alternativesOpen ? "chevron.up" : "chevron.down")
            }.buttonStyle(.borderless).padding(.top, 6)
        }
    }

    private var modePicker: some View {
        Picker(text("Mode", "Режим"), selection: $mode) {
            ForEach(SmartSelect.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
        }.disabled(catalog.progress != nil)
    }

    private func refreshSmartSelect() {
        #if ZUN_WORKSPACE_TEST
        if let fixture = catalog.workspaceEstimate { snapshot = fixture; return }
        #endif
        snapshot = SmartSelect.snapshot(root: catalog.root, installed: catalog.ggufs, goal: goal, mode: mode)
    }

    private func choose(_ option: SmartSelect.Option) {
        guard canChoose, option.fits, !catalog.busy, catalog.progress == nil, !catalog.hasPausedTransfer else { return }
        let current = SmartSelect.snapshot(root: catalog.root, installed: catalog.ggufs, keeping: option.id, goal: goal, mode: mode)
        snapshot = current
        guard current.options.contains(where: { $0.id == option.id && $0.fits && $0.local == option.local }) else { return }
        catalog.installRecommended(option.variant)
    }

    private func starter(_ option: SmartSelect.Option) -> some View {
        let local = option.local.fileID != nil
        let name = option.title.split(separator: "-").prefix(2).joined(separator: " ")
        return VStack(alignment: .leading, spacing: 14) {
            if let reason = option.reason {
                Label(reason, systemImage: "exclamationmark.circle").font(.headline)
                if let recovery = option.recovery {
                    Text(recovery).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Button(text("Check again", "Проверить снова")) { refreshSmartSelect() }
                    .controlSize(.large).buttonBorderShape(.capsule)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(text("Recommended for your Mac", "Рекомендуем для вашего Mac")).font(.headline)
                        Text("\(name) · \(option.purpose)").foregroundStyle(.secondary).help(option.title)
                    }
                    Spacer()
                }
                Button { choose(option) } label: {
                    Label(local ? text("Check and open", "Проверить и открыть") :
                            text("Download", "Скачать") + " · " + ByteCountFormatter.string(fromByteCount: option.variant.asset.size, countStyle: .file),
                          systemImage: local ? "checkmark" : "arrow.down.circle")
                        .font(.system(size: 15, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 44)
                        .foregroundStyle(.white).background(Color(red: 0.84, green: 0.29, blue: 0), in: Capsule())
                        .contentShape(Capsule())
                }.buttonStyle(.plain).disabled(catalog.busy || catalog.root == nil || catalog.preparingRuntime)
                Text(GGUFModel.executable == nil && !local
                     ? text("Setup needs about 18 MB more. Messages stay on this Mac.",
                            "Для настройки нужно ещё около 18 МБ. Сообщения остаются на Mac.")
                     : text("Your messages stay on this Mac.", "Ваши сообщения остаются на этом Mac."))
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 20))
    }

    private func smartCard(_ option: SmartSelect.Option, recommended: Bool) -> some View {
        let variant = option.variant
        let local = option.local.fileID != nil
        let action = local ? text("Verify & select", "Проверить и выбрать") : text("Download", "Скачать")
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(expert ? option.title : option.title.split(separator: "-").prefix(2).joined(separator: " "))
                        .font(.headline).help(option.title)
                    if recommended {
                        Label(text("Recommended", "Рекомендуем"), systemImage: "star.fill")
                            .font(.caption.weight(.medium))
                    }
                }
                let size = local ? text("On this Mac", "На Mac") : memory(variant.asset.size)
                Text(verbatim: "\(option.purpose) · \(size)").font(.callout).foregroundStyle(.secondary)
                if expert {
                    Text("GGUF · RAM ≈ \(memory(GGUFModel.budget(variant.asset.size))) · \(variant.revision.prefix(8))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let reason = option.reason {
                    Label(reason, systemImage: "exclamationmark.circle").font(.callout)
                }
            }.accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(action) {
                choose(option)
            }.accessibilityLabel("\(action) · \(option.title)")
                .buttonStyle(.borderedProminent).tint(recommended ? Color.orange : Color.secondary)
                .disabled(!option.fits || catalog.busy || catalog.preparingRuntime ||
                          catalog.progress != nil || catalog.hasPausedTransfer || catalog.root == nil)
        }.padding(.horizontal, 14).padding(.vertical, 11)
            .background(Color.orange.opacity(recommended ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .bottom) { if !recommended { Divider().padding(.horizontal, 14) } }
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
            HStack(spacing: 10) {
                ZunFox(size: 42, mood: foxMood).foregroundStyle(.orange)
                Text(text("How can I help?", "Чем могу помочь?"))
                    .font(.system(size: 28, weight: .medium)).accessibilityAddTraits(.isHeader)
            }
            if !expert && archive == nil && runtime.canSubmit(catalog) {
                HStack(spacing: 8) {
                    suggestion("text.alignleft", text("Summarize", "Сократить текст"),
                               text("Summarize the main points of this text:\n", "Кратко изложи главное в этом тексте:\n"))
                    suggestion("lightbulb", text("Brainstorm", "Найти идеи"),
                               text("Suggest five ideas for ", "Предложи пять идей для "))
                    suggestion("list.bullet", text("Make a plan", "Составить план"),
                               text("Help me make a step-by-step plan for ", "Помоги составить пошаговый план для "))
                }.opacity(runtime.draft.isEmpty ? 1 : 0)
                    .disabled(!runtime.draft.isEmpty).accessibilityHidden(!runtime.draft.isEmpty)
                    .animation(motion, value: runtime.draft.isEmpty)
            }
            if !external && catalog.mlx {
                if let info = catalog.inspection, let parts = info.weights.shards {
                    if expert {
                        Text("Safetensors · \(parts) × · \(memory(info.weights.fileBytes))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        if let plan = try? MLXChat.plan(inspection: info, name: catalog.serverTitle, free: estimatedFreeRAM()),
                           expert || plan.status == "BLOCKED" || !plan.problems.isEmpty {
                            Text(plan.problems.first ?? plan.summary)
                                .font(.callout)
                                .foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                }
            } else if !external, let file = catalog.gguf {
                VStack(spacing: 5) {
                    if expert {
                        Text("GGUF · llama.cpp · \(memory(file.size))").font(.callout).foregroundStyle(.secondary)
                    }
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        if let available = estimatedFreeRAM() {
                            let plan = file.estimate(available: available, context: runtime.context(for: file, available: available),
                                                     cache: runtime.options(for: file).cache)
                            if expert || plan.status == "BLOCKED" {
                                Text(plan.summary).font(.callout)
                                    .foregroundStyle(plan.status == "BLOCKED" ? Color.orange : Color.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                    }
                }.padding(.horizontal, 24)
            } else if !catalog.busy && !catalog.serverMode && catalog.localModel == nil && runtime.child == nil {
                Button { catalog.libraryOpen = true } label: {
                    Label(text("Choose a model to start", "Выбрать модель для чата"), systemImage: "cube")
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        }.frame(maxWidth: .infinity).opacity(entered ? 1 : 0)
    }

    private func suggestion(_ symbol: String, _ title: String, _ draft: String) -> some View {
        Button {
            guard runtime.draft.isEmpty, runtime.canSubmit(catalog) else { return }
            runtime.draft = draft
            focused = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(.orange)
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
            }.font(.callout).padding(.horizontal, 12).frame(height: 34)
                .background(.primary.opacity(0.045), in: Capsule()).contentShape(Capsule())
        }.buttonStyle(ChatIconStyle()).help(text("Add to draft", "Вставить в черновик"))
    }

    private var feed: some View {
        ScrollViewReader { reader in
            GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 23) {
                    ForEach(messages) { message in
                        if message.role == "user" {
                            VStack(alignment: .trailing, spacing: 3) {
                                bubble(message.content)
                                if archive == nil, runtime.ready, !runtime.asking, runtime.draft.isEmpty {
                                    HStack(spacing: 2) {
                                        icon("pencil", text("Edit as a branch", "Изменить в новой ветке")) {
                                            runtime.revise(message, again: false, catalog: catalog)
                                            focused = true
                                        }
                                        icon("arrow.clockwise", text("Regenerate", "Ответить заново")) {
                                            runtime.revise(message, again: true, catalog: catalog)
                                        }
                                    }
                                }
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
                }.padding(.vertical, 16).frame(maxWidth: 730).padding(.horizontal, 26)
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
                    let title = text("Latest message", "К последнему сообщению")
                    Button {
                        followBottom = true
                        withAnimation(motion) { reader.scrollTo("end", anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down").font(.system(size: 15, weight: .medium))
                            .frame(width: 34, height: 34).foregroundStyle(.white)
                            .background(Color(red: 1, green: 90/255, blue: 0).opacity(0.85), in: Circle())
                            .contentShape(Circle()).shadow(color: .orange.opacity(0.22), radius: 8, y: 6)
                    }.buttonStyle(.plain).help(title).accessibilityLabel(title).padding(.bottom, 14)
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
            if value == nil {
                HStack {
                    ZunFox(size: 24, mood: .working).foregroundStyle(.orange)
                    Text(text("Replying…", "Отвечаю…")).foregroundStyle(.secondary)
                    Spacer()
                    Text(runtime.startedAt, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                    icon("stop.fill", text("Stop", "Остановить")) { runtime.cancelAnswer() }
                }
            }
            ReasoningView(content: reasoning, active: false)
            if let value {
                ChatMarkup(source: value).font(.system(size: 15)).lineSpacing(5)
                CopyButton(value: value, title: text("Copy reply", "Скопировать ответ"))
            }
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
                if catalog.serverMode || external {
                    if expert || external || runtime.pendingQuestion != nil || (runtime.stableSwap && catalog.gguf == nil && !catalog.mlx) ||
                       !runtime.serverNote.isEmpty || catalog.message != nil || !runtime.canStart(catalog) {
                        serverControls
                    }
                }
                composer
                HStack {
                    if runtime.cooling {
                        Text(text("Waiting for <55 °C", "Ждём охлаждения до <55 °C"))
                    } else if external || catalog.serverMode {
                        if expert {
                            Text(text("Local · \(runtime.limit) tokens per reply", "Локально · до \(runtime.limit) токенов на ответ"))
                        }
                    } else if ended {
                        Text(text("Next message starts a new chat", "Следующее сообщение — в новом чате"))
                    } else if runtime.status.state == "waiting", let chat = runtime.local {
                        Text(text("Next question: \(chat.submitted + 1)/\(LocalChat.turns) · 60 s",
                                  "Следующий вопрос: \(chat.submitted + 1)/\(LocalChat.turns) · 60 с"))
                    } else if (!empty || expert) && runtime.localThinking {
                        Text(text("Thinking · One question · 64 tokens", "Размышления · Один вопрос · 64 токена"))
                    } else if !empty || expert {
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
                Text(!expert ? (runtime.ready ? text("Ready", "Можно писать") :
                    runtime.pendingQuestion != nil ? text("Loading model…", "Загружаем модель…") : text("Model", "Модель")) :
                    catalog.mirai ? "Metal · DFlash · 128K" : catalog.mlx ? "MLX · β" : catalog.gguf == nil ? "ZUN 0.1 · \(runtime.profile.capitalized)" : "llama.cpp · GGUF")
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
                } else if !catalog.mirai && !catalog.mlx && catalog.gguf == nil && runtime.helper == nil {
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
            if !external && (expert || runtime.stableSwap) && runtime.helper != nil && catalog.gguf == nil && !catalog.mlx && !catalog.mirai {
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
        Section(text("Local server", "Локальный сервер")) {
            ForEach(Mirai.worker == nil ? Runtime.models : Mirai.names + [Runtime.models[0]], id: \.self) { name in
                if catalog.models.contains(where: { $0.name == name && $0.missing.isEmpty }) {
                    Button(Mirai.names.contains(name) ? name : "Inkling Mini · ZUN Q4") {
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

    private var placeholder: String {
        catalog.serverMode && !external
            ? text("Ask to start the model…", "Задайте вопрос для запуска…")
            : text("Message ZUN…", "Сообщение…")
    }

    private func reasoningMenu(muse: Bool) -> some View {
        let selection = muse ? $runtime.museEffort : $runtime.effort
        let title = text("Reasoning", "Рассуждения")
        let levels: [(id: String, name: String)] = [
            ("default", text("Auto", "Авто")), ("disabled", text("Off", "Выкл.")),
            ("low", text("Low", "Низкий")), ("medium", text("Medium", "Средний")),
            ("high", text("High", "Высокий")), ("xhigh", text("Extra high", "Максимальный"))
        ]
        let choices = muse ? levels.dropFirst(2) : levels.dropLast()
        let current = choices.first { $0.id == selection.wrappedValue }?.name ?? title
        return Menu {
            Picker(title, selection: selection) {
                ForEach(choices, id: \.id) { level in Text(level.name).tag(level.id) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "brain")
                Text(current).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.bold())
            }.frame(minHeight: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(title).accessibilityValue(current).help("\(title): \(current)")
        .disabled(runtime.asking || runtime.pendingQuestion != nil)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 13) {
            TextField("", text: busy ? .constant("") : $runtime.draft, axis: .vertical)
                .lineLimit(1...5).textFieldStyle(.plain).font(.system(size: 16))
                .accessibilityLabel(placeholder)
                .overlay(alignment: .leading) {
                    if runtime.draft.isEmpty && !busy {
                        Text(placeholder).font(.system(size: 16)).lineLimit(1)
                            .foregroundStyle(Color(white: scheme == .dark ? 0.69 : 0.42))
                            .padding(.leading, 3).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .frame(minHeight: empty ? 32 : 22, alignment: .topLeading)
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
                if catalog.gguf != nil || catalog.mirai {
                    PerformanceMenu(active: runtime.activeMode)
                }
                if catalog.gguf?.museGlimmer == true {
                    reasoningMenu(muse: true)
                } else if catalog.gguf?.smartQwen == true {
                    Toggle(isOn: $runtime.qwenThinking) {
                        Label(text("Think", "Обдумать"), systemImage: "brain")
                    }.toggleStyle(.button).tint(.orange)
                        .disabled(runtime.asking || runtime.pendingQuestion != nil)
                        .help(text("Reasoning shares the reply budget.", "Размышления входят в лимит ответа."))
                } else if (external || catalog.serverMode) && catalog.gguf == nil && !catalog.mlx {
                    reasoningMenu(muse: false)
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
                .shadow(color: .black.opacity(0.055), radius: 8, y: 3)
        }
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.primary.opacity(focused ? 0.29 : 0.13)))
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
                    if !expert && !external && runtime.canStart(catalog) {
                        Button(text("Check memory", "Проверить память")) { runtime.start(catalog, checkOnly: true) }
                        Button(text("Start without sending", "Запустить без отправки")) { runtime.start(catalog) }
                    }
                    if catalog.mirai {
                        Text("Qwen4 · Metal · DFlash · 128K")
                    } else if catalog.mlx {
                        Text(text("MLX · 4K · local process", "MLX · 4K · локальный процесс"))
                    } else if let gguf = catalog.gguf {
                        contextControls(gguf)
                    } else {
                        Picker(text("Mode", "Режим"), selection: $runtime.profile) {
                            ForEach(Runtime.profiles, id: \.self) { Text($0.capitalized).tag($0) }
                        }.disabled(runtime.child != nil)
                    }
                    if catalog.gguf != nil || catalog.mlx || catalog.mirai {
                        Label(text("Automatic memory protection", "Автоматическая защита памяти"), systemImage: "shield")
                        Text(text("ZUN checks memory pressure, available RAM and temperature. Existing swap is OK.",
                                  "ZUN проверяет нагрузку на память, свободную ОЗУ и температуру. Занятый swap допустим."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Toggle(text("Stable swap", "Swap без роста"), isOn: $runtime.stableSwap)
                            .toggleStyle(.switch).disabled(runtime.child != nil)
                        Text(text("Until ZUN quits. Up to 512 MiB, stop on any increase.",
                                  "До выхода из ZUN. До 512 МиБ, остановка при любом росте."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Stepper(text("Tokens: ", "Токены: ") + "\(runtime.limit)", value: $runtime.limit,
                            in: 64...2048, step: 64).disabled(runtime.asking || runtime.pendingQuestion != nil)
                    if catalog.gguf != nil || catalog.mirai { Button(Page.network.title) { show(.network) } }
                    if expert { Button(text("Server settings…", "Настройки сервера…")) { show(.server) } }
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
        VStack(alignment: .leading, spacing: 12) {
            Picker(text("Theme", "Тема"), selection: $theme) {
                Text(text("System", "Системная")).tag("system")
                Text(text("Light", "Светлая")).tag("light")
                Text(text("Dark", "Тёмная")).tag("dark")
            }.pickerStyle(.segmented)
            Divider()
            Toggle(text("Show chat history in the browser", "Показывать историю чатов в браузере"), isOn: $browserHistory)
            Text(text("Connected ZUN tabs can read past chats, including imports. This does not turn on saving.",
                      "Подключённые вкладки ZUN смогут читать прошлые чаты, включая импортированные. Сохранение на диске включается отдельно."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(text("Save chats on this Mac", "Сохранять чаты на этом Mac"),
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
            Text(runtime.storesHistory
                 ? text("Chats are saved on this Mac without encryption. Switching this off keeps the existing file.",
                        "Чаты сохраняются на этом Mac без шифрования. Если отключить сохранение, прежний файл останется.")
                 : text("New conversations disappear when you quit ZUN. Turn this on to keep them on this Mac.",
                        "Новые разговоры исчезнут при выходе из ZUN. Включите сохранение, чтобы вернуться к ним позже."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !runtime.historyWarning.isEmpty { Text(runtime.historyWarning).foregroundStyle(.orange) }
            if runtime.storesHistory {
                Button(text("Show folder", "Показать папку")) { NSWorkspace.shared.open(ChatStorage.folder) }
            }
            HStack {
                Button { transfer(importing: true) } label: {
                    Label(text("Import…", "Импорт…"), systemImage: "square.and.arrow.down")
                }
                Button { transfer(importing: false) } label: {
                    Label(text("Export…", "Экспорт…"), systemImage: "square.and.arrow.up")
                }.disabled(runtime.history.isEmpty && runtime.messages.isEmpty)
            }
            if !transferError.isEmpty { Text(transferError).foregroundStyle(.orange) }
            Divider()
            modePicker.help(text("Applied on selection and next GGUF launch. Auto uses Quiet on battery, in Low Power Mode or when warm.",
                                 "При подборе и следующем запуске GGUF. Авто выбирает тихий режим на батарее, при энергосбережении или нагреве."))
            Picker(text("Unload idle model", "Выгрузка при простое"), selection: $idle) {
                Text(text("Never", "Никогда")).tag(0)
                ForEach([5, 15, 30, 60], id: \.self) { n in Text("\(n) " + text("min", "мин")).tag(n) }
            }.help(text("Only for GGUF and MLX models started by ZUN.", "Только для моделей GGUF и MLX, запущенных в ZUN."))
            Divider()
            Toggle(text("Expert controls", "Экспертные настройки"), isOn: $expert)
        }.toggleStyle(.switch).padding(.horizontal, 22).padding(.bottom, 28).frame(maxWidth: 590, alignment: .leading)
    }

    private func contextControls(_ model: GGUFModel) -> some View {
        let options = runtime.options(for: model)
        let locked = runtime.child != nil || runtime.asking
        return VStack(alignment: .leading, spacing: 6) {
            if model.contexts.count > 1 {
                Picker(text("Context", "Контекст"), selection: Binding(
                    get: { runtime.options(for: model).context },
                    set: { runtime.chooseContext($0, for: model) }
                )) {
                    Text(text("Auto", "Авто")).tag(nil as Int?)
                    ForEach(model.contexts, id: \.self) { size in Text("\(size / 1024)K").tag(Optional(size)) }
                }.disabled(locked)
            } else {
                Text("llama.cpp · 4K")
            }
            Picker(text("Extra RAM cache", "Доп. кеш в ОЗУ"), selection: Binding(
                get: { runtime.options(for: model).cache },
                set: { runtime.chooseCache($0, for: model) }
            )) {
                ForEach(GGUFModel.Cache.allCases, id: \.self) { cache in
                    Text(cache == .off ? text("Off", "Выкл.") : "\(cache.rawValue)" + text(" MiB", " МиБ")).tag(cache)
                }
            }.disabled(locked)
            Text(locked ? text("Stop the model to change these settings.", "Для изменения настроек остановите модель.")
                 : text("Extra prompt cache is cleared when the server stops.",
                        "Дополнительный кеш запросов очищается при остановке сервера."))
                .font(.caption).foregroundStyle(.secondary)
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                let free = estimatedFreeRAM()
                let tokens = runtime.context(for: model, available: free)
                let required = model.budget(context: tokens) + options.cache.bytes
                let extra = model.budget(context: tokens) - GGUFModel.budget(model.size)
                Text("\(tokens / 1024)K · RAM ≈ \(memory(required))")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if extra > 0 {
                    Text("+\(memory(extra))" + text(" KV vs 4K", " для KV сверх 4K"))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !locked, let free, required > free {
                    Text(text("Short by ", "Не хватает ") + memory(required - free))
                        .font(.caption).foregroundStyle(.orange)
                } else if !locked && options.context == nil {
                    Text(text("Auto checks free RAM again at launch.", "Авто повторно проверит память при запуске."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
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

struct PerformanceMenu: View {
    let active: SmartSelect.Mode?
    @AppStorage("studioMode") private var mode: SmartSelect.Mode = .auto

    var body: some View {
        let title = text("Performance", "Производительность")
        Menu {
            if let active {
                Text(text("Running: ", "Сейчас: ") + active.title)
                Divider()
            }
            Picker(active == nil ? title : text("Next launch", "При следующем запуске"), selection: $mode) {
                ForEach(SmartSelect.Mode.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }.pickerStyle(.inline)
        } label: {
            Label((active ?? mode).title, systemImage: "speedometer")
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel(title).accessibilityValue((active ?? mode).title)
        .help(active == nil
            ? text("Auto chooses Quiet on battery, in Low Power Mode or when warm. Otherwise it uses Balanced.",
                   "Авто выбирает тихий режим на батарее, при энергосбережении или нагреве. В остальных случаях — баланс.")
            : text("Changes apply the next time the model starts.", "Изменения вступят в силу при следующем запуске модели."))
    }
}

private struct ArchivedChatRow: View {
    @ObservedObject var runtime: Runtime
    let item: ChatRecord
    @Binding var selection: ChatRecord?
    @ViewState private var renaming = false
    @ViewState private var deleting = false
    @ViewState private var name = ""

    private var selected: Bool { selection?.id == item.id }

    private func edit(_ change: (inout ChatRecord) -> Void) {
        guard let index = runtime.history.firstIndex(where: { $0.id == item.id }) else { return }
        change(&runtime.history[index])
        if selected { selection = runtime.history[index] }
    }

    @ViewBuilder private var actions: some View {
        Button {
            edit { $0.togglePin() }
        } label: {
            Label(item.isPinned ? text("Unpin", "Открепить") : text("Pin", "Закрепить"),
                  systemImage: item.isPinned ? "pin.slash" : "pin")
        }
        Button {
            name = ChatRecord.cleanTitle(item.title)
            renaming = true
        } label: {
            Label(text("Rename", "Переименовать"), systemImage: "pencil")
        }
        Divider()
        Button(role: .destructive) { deleting = true } label: {
            Label(text("Delete", "Удалить"), systemImage: "trash")
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button { selection = item } label: {
                HStack(spacing: 6) {
                    if item.isPinned {
                        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.orange)
                            .accessibilityLabel(text("Pinned", "Закреплён"))
                    }
                    Text(verbatim: item.title).lineLimit(1)
                    Spacer(minLength: 0)
                }.padding(.leading, 10).frame(height: 35).contentShape(Rectangle())
            }.buttonStyle(ChatIconStyle(compact: true)).accessibilityAddTraits(selected ? .isSelected : [])
            Menu { actions } label: {
                Image(systemName: "ellipsis").frame(width: 26, height: 30)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).fixedSize()
                .accessibilityLabel(text("Chat actions", "Действия с чатом")).padding(.trailing, 4)
        }
        .background(.primary.opacity(selected ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 9))
        .contextMenu { actions }
        .alert(text("Rename chat", "Переименовать чат"), isPresented: $renaming) {
            TextField(text("Chat title", "Название чата"), text: $name)
            Button(text("Cancel", "Отмена"), role: .cancel) {}
            Button(text("Save", "Сохранить")) { edit { $0.rename(name) } }
                .disabled(name.count > 90)
        } message: {
            Text(text("Up to 90 characters. Leave blank to use the first message.",
                      "До 90 символов. Оставьте поле пустым для названия по первому сообщению."))
        }
        .alert(text("Delete chat?", "Удалить чат?"), isPresented: $deleting) {
            Button(text("Cancel", "Отмена"), role: .cancel) {}
            Button(text("Delete", "Удалить"), role: .destructive) {
                if selected { selection = nil }
                runtime.history.removeAll { $0.id == item.id }
            }
        } message: {
            let scope = runtime.storesHistory
                ? text("This also deletes it from local history.", "Чат также удалится из локальной истории.")
                : text("History is off. Only this session’s copy will be removed.",
                       "Запись истории отключена. Удалится только копия в текущей сессии.")
            Text(verbatim: item.title + "\n\n" + scope)
        }
    }
}

struct ChatIconStyle: ButtonStyle {
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.12 : hovered ? 0.075 : 0),
                        in: RoundedRectangle(cornerRadius: compact ? 10 : 18))
            .animation(reduced ? nil : .smooth(duration: 0.16), value: hovered)
            .animation(reduced ? nil : .smooth(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}
