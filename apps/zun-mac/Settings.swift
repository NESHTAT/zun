import SwiftUI

struct QwenProfilePicker: View {
    @ObservedObject var runtime: Runtime

    var body: some View {
        HStack {
            Picker(text("Profile", "Профиль"), selection: $runtime.qwenMode) {
                ForEach(Runtime.QwenMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode).disabled(mode == .auto && runtime.helper == nil)
                }
            }.pickerStyle(.menu).fixedSize().disabled(runtime.child != nil)
            if runtime.qwenMode == .performance {
                Text(text("Best for short replies", "Для коротких ответов")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// Use the property wrapper on Command Line Tools without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

enum Page: String, CaseIterable {
    case insights, modelDetails
    case status, server, network, performance, system, logs, privacy, chat, preferences, models, about, workspace
    var title: String {
        switch self {
        case .status: text("Overview", "Обзор")
        case .insights: text("Chat insights", "Аналитика чата")
        case .server: text("Server", "Сервер")
        case .network: text("Local API", "Локальный API")
        case .performance: text("Performance", "Производительность")
        case .system: text("Monitoring", "Мониторинг")
        case .logs: text("Logs", "Логи")
        case .privacy: text("History & privacy", "История и приватность")
        case .chat: text("Chat with ZUN", "Чат с ZUN")
        case .preferences: text("Chat settings", "Настройки чата")
        case .models: text("Models", "Модели")
        case .modelDetails: text("Model details", "Сведения о моделях")
        case .about: text("About & updates", "О ZUN и обновления")
        case .workspace: text("Control Center", "Центр управления")
        }
    }
    func matchesSettings(_ query: String) -> Bool {
        let keywords: String = switch self {
        case .preferences: "Dock Quick shortcut theme appearance light dark system idle expert тема внешний вид светлая тёмная системная простой выгрузка быстрый чат клавиши интерфейс"
        case .privacy: "privacy history browser import export local save chats JSON история приватность конфиденциальность браузер импорт экспорт сохранение сохранять чаты переписка на этом Mac"
        case .system: "CPU GPU RAM Mac monitoring temperature thermal speed tokens memory температура нагрев нагрузка скорость токены память ОЗУ"
        case .status: "cache tokens statistics session кеш кэш токены статистика сессия"
        case .performance: "memory budget reasoning limit tokens память бюджет рассуждения лимит токены"
        case .models: "GGUF MLX Metal Qwen download library context cache скачать загрузки библиотека контекст кеш кэш"
        case .network: "API key port browser ключ порт браузер"
        case .server: "runtime engine model запуск движок модель"
        case .workspace: "Metal MLX Qwen engine context движок контекст"
        case .insights: "statistics analytics статистика аналитика"
        case .logs: "events ошибки события"
        case .about: "version update версия обновление"
        default: ""
        }
        let terms = title + " " + keywords
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { terms.localizedStandardContains(String($0)) }
    }

    var symbol: String {
        switch self {
        case .status: "gauge.with.dots.needle.50percent"
        case .insights: "chart.bar.xaxis"
        case .server: "server.rack"
        case .network: "globe"
        case .performance: "bolt.fill"
        case .system: "waveform.path.ecg"
        case .logs: "scroll"
        case .privacy: "lock"
        case .chat: "bubble.left.and.bubble.right"
        case .preferences: "slider.horizontal.3"
        case .models, .modelDetails: "cube"
        case .about: "info.circle"
        case .workspace: "gauge.with.dots.needle.67percent"
        }
    }
}

@MainActor final class Route: ObservableObject {
    #if ZUN_WORKSPACE_TEST
    var monitorFixture: [MonitorPoint]?
    @Published var engineFixture: WorkspaceMenu.Snapshot?
    #endif
    let document = LocalDocument()
    @Published var projectsOpen = false
    @Published var selectedProject: UUID?
    var projectFile = URL.applicationSupportDirectory.appendingPathComponent("ZUN Studio/Projects/library.json")
    @Published var editorOpen = false
    @Published var memoryWait: LaunchWait?
    @Published var visible = false
    @Published var page = Page.chat
    @Published var search = ""
}

extension View {
    func tile() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(.primary.opacity(0.048), in: RoundedRectangle(cornerRadius: 13))
    }
}

private func heading(_ title: String) -> some View {
    Text(title.uppercased()).font(.caption.bold()).tracking(0.8).foregroundStyle(.secondary)
}

private func percent(_ stats: Totals) -> String {
    stats.cacheRate.map { String(format: "%.1f%%", 100 * $0) } ?? "—"
}

struct ServiceSummary: View {
    @ObservedObject var runtime: Runtime
    var body: some View {
        VStack(spacing: 10) {
            heading(runtime.local == nil ? text("Server", "Сервер") : "ZUN · Metal")
            StatRow("ZUN", value: runtime.label)
            StatRow(text("Tokens returned", "Выдано токенов"), value: runtime.status.returned_tokens?.formatted() ?? "—")
            Divider()
            heading(text("ZUN chat · session", "Чат ZUN · сессия"))
            StatRow(text("Requests", "Запросы"), value: runtime.session.requests.formatted())
            StatRow(text("Input", "Вход"), value: runtime.session.prompt.formatted())
            StatRow(text("Output", "Выход"), value: runtime.session.generated.formatted())
            StatRow(text("Cache hit rate", "Эффективность кеша"), value: percent(runtime.session))
        }.monospacedDigit()
    }
}

struct SettingsWindow<Preferences: View>: View {
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searching: Bool
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ObservedObject var route: Route
    let openChat: () -> Void
    let preferences: () -> Preferences
    @AppStorage("appearance") private var theme = "system"
    @ViewState private var lifetime = false
    @ViewState private var confirmReset = false
    @ViewState private var copied = ""
    @ObservedObject private var updates = UpdateTransfer.shared
    private var muted: Color { Color(white: scheme == .dark ? 0.69 : 0.36) }

    private var sections: [(String, [Page])] {
        let all: [(String, [Page])] = catalog.optimized ? [
            ("ZUN", [.preferences, .privacy, .models, .workspace, .insights, .system, .about])
        ] : [
            (text("Application", "Приложение"), [.preferences, .privacy, .models]),
            (text("Activity", "Активность"), [.status, .insights, .system, .performance]),
            (text("Advanced", "Дополнительно"), [.server, .network, .logs]),
            ("ZUN", [.about])
        ]
        let query = route.search.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.compactMap { name, pages in
            let matches = pages.filter { $0.matchesSettings(query) }
            return matches.isEmpty ? nil : (name, matches)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                Button {
                    openChat()
                } label: {
                    Label(text("Back to chat", "Назад в чат"), systemImage: "chevron.left")
                        .font(.chat(14, weight: .medium)).frame(maxWidth: .infinity, alignment: .leading).padding(7)
                        .contentShape(Rectangle())
                }.buttonStyle(ChatIconStyle(compact: true)).keyboardShortcut(.cancelAction)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(muted)
                    TextField(text("Search settings", "Поиск настроек"), text: $route.search)
                        .textFieldStyle(.plain).focused($searching)
                        .onSubmit {
                            if let page = sections.first?.1.first { route.page = page; searching = false }
                        }
                        .onExitCommand { if route.search.isEmpty { searching = false } else { route.search = "" } }
                    if !route.search.isEmpty {
                        Button { route.search = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                            .accessibilityLabel(text("Clear search", "Очистить поиск"))
                    }
                }.font(.chat(13)).padding(.horizontal, 12).frame(height: 34)
                    .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(searching ? muted : .clear).allowsHitTesting(false))
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        let visible = sections
                        ForEach(visible, id: \.0) { section in
                            group(section.0, section.1)
                        }
                        if visible.isEmpty {
                            Text(text("No matching sections", "Разделы не найдены")).foregroundStyle(muted).padding(8)
                            Button(text("Clear search", "Сбросить поиск")) { route.search = ""; searching = true }
                                .buttonStyle(.plain).padding(8)
                        }
                    }
                }.id(route.search)
            }.padding(.horizontal, 12).padding(.top, 34).frame(width: 218)
                .padding(.vertical, 7).padding(.leading, 7)
            VStack(alignment: .leading, spacing: 0) {
                Text(route.page.title).font(.chat(20, weight: .semibold)).padding(.horizontal, 22).frame(height: 58)
                    .accessibilityAddTraits(.isHeader)
                if route.page == .preferences || route.page == .privacy {
                    ScrollView { preferences().frame(maxWidth: .infinity, alignment: .leading) }
                        .id(route.page)
                } else if route.page == .models {
                    ModelLibrary(catalog: catalog, runtime: runtime, windowVisible: route.visible,
                                 waiting: route.memoryWait != nil, openChat: openChat)
                } else if route.page == .modelDetails {
                    LibraryView(catalog: catalog, runtime: runtime, windowVisible: route.visible)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if [.status, .server].contains(route.page) { banner }
                            if !runtime.problem.isEmpty && route.page != .workspace && route.page != .about {
                                Label(runtime.problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            }
                            content
                        }.padding(.horizontal, 18).padding(.bottom, 22).frame(maxWidth: .infinity, alignment: .leading)
                    }.id(route.page)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(white: scheme == .dark ? 15/255 : 251/255), in: RoundedRectangle(cornerRadius: 16))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.vertical, 7).padding(.trailing, 7)
        }
        .frame(minWidth: 820, minHeight: 540)
        .background(Color(white: scheme == .dark ? 3/255 : 240/255))
        .ignoresSafeArea()
        .onAppear { applyTheme() }
        .onChange(of: theme) { applyTheme() }
    }

    private func applyTheme() {
        NSApp.appearance = theme == "system" ? nil : NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
    }

    @ViewBuilder private func group(_ name: String, _ matches: [Page]) -> some View {
        Group {
            Text(name).font(.chat(12, weight: .medium)).foregroundStyle(muted).padding(.leading, 7).padding(.top, 10)
                .accessibilityAddTraits(.isHeader)
            ForEach(matches, id: \.self) { page in
                Button {
                    route.page = page
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: page.symbol).frame(width: 18)
                            .foregroundStyle(route.page == page ? Color.primary : muted)
                        Text(page.title).font(.chat(13, weight: route.page == page ? .medium : .regular))
                            .lineLimit(1).minimumScaleFactor(0.85)
                        if page == .about, updates.release != nil {
                            Spacer(minLength: 0)
                            Circle().fill(.primary).frame(width: 7, height: 7)
                                .accessibilityLabel(text("Update available", "Доступно обновление"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(.primary.opacity(route.page == page ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }.buttonStyle(ChatIconStyle(compact: true))
                    .accessibilityAddTraits(route.page == page ? .isSelected : [])
            }
        }
    }

    private var banner: some View {
        HStack(spacing: 12) {
            RibbonFox().frame(width: 36, height: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("ZUN").font(.title2.bold())
                    Text(runtime.label).font(.caption.bold()).padding(.horizontal, 9).padding(.vertical, 4)
                        .background(.primary.opacity(0.08), in: Capsule())
                }
                Text(runtime.status.model ?? catalog.selection ?? text("Select a model", "Выберите модель"))
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            Spacer()
            if runtime.child != nil {
                Button { runtime.stop() } label: { Label(runtime.stopTitle, systemImage: "stop.fill") }
                    .disabled(runtime.status.state == "stopping")
            } else if runtime.canStart(catalog) {
                Button { runtime.start(catalog) } label: { Label(text("Start server", "Запустить сервер"), systemImage: "play.fill") }
            } else {
                Button(runtime.metalHelper(catalog) == nil ? text("Connect runtime…", "Подключить движок…") : text("Choose model", "Выбрать модель")) {
                    if runtime.metalHelper(catalog) == nil { runtime.chooseRuntime(catalog) } else { route.page = .server }
                }
            }
        }.controlSize(.large).tile()
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading(name)
            Text(value).font(.title2.bold()).monospacedDigit()
        }.tile()
    }

    private var overview: some View {
        let totals = lifetime ? runtime.lifetime : runtime.session
        let hasData = totals.requests > 0
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                heading(text("Chat statistics", "Статистика чата"))
                Spacer()
                Picker("", selection: $lifetime) {
                    Text(text("Session", "Сессия")).tag(false)
                    Text(text("All time", "За всё время")).tag(true)
                }.pickerStyle(.segmented).frame(width: 215)
                if lifetime {
                    Button { confirmReset = true } label: { Image(systemName: "trash") }.buttonStyle(.plain)
                        .confirmationDialog(text("Clear lifetime totals?", "Очистить общую статистику?"), isPresented: $confirmReset) {
                            Button(text("Clear", "Очистить"), role: .destructive) { runtime.clearTotals() }
                        }
                }
            }
            HStack {
                metric(text("Input tokens", "Входные токены"), hasData ? totals.prompt.formatted() : "—")
                metric(text("Cached", "Из кеша"), totals.reportedCache?.formatted() ?? "—")
                metric(text("Cache hit rate", "Эффективность кеша"), percent(totals))
            }
            HStack {
                metric(text("Output tokens", "Выходные токены"), hasData ? totals.generated.formatted() : "—")
                metric(text("Mean response time", "Среднее время ответа"),
                       hasData ? String(format: "%.2f s", totals.seconds / Double(totals.requests)) : "—")
            }
            heading(text("Active now", "Активно сейчас")).padding(.top, 12)
            VStack(alignment: .leading, spacing: 12) {
                if runtime.local != nil {
                    LabeledContent(catalog.localTitle, value: runtime.label)
                } else if let name = runtime.status.model {
                    Text(name).font(.headline)
                    LabeledContent(text("Profile", "Профиль"), value: runtime.status.profile ?? "—")
                    LabeledContent(text("Server output tokens", "Выдано сервером"), value: runtime.status.returned_tokens?.formatted() ?? "—")
                    if let t = runtime.status.telemetry {
                        LabeledContent("GPU", value: t.gpu_c.map { String(format: "%.1f °C", $0) } ?? "—")
                        LabeledContent(text("Fans", "Вентиляторы"), value: t.fans_rpm?.map { "\(Int($0)) rpm" }.joined(separator: " · ") ?? "—")
                        LabeledContent("Swap", value: t.swap_bytes.map(memory) ?? "—")
                    }
                } else {
                    Text(text("No model loaded", "Нет загруженных моделей"))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 12)
                }
            }.tile()
            heading(text("Recent events", "Последние события")).padding(.top, 12)
            eventList(4)
        }
    }

    private func eventList(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if runtime.events.isEmpty { Text(text("No events yet", "Событий пока нет")).foregroundStyle(.secondary) }
            ForEach(Array(runtime.events.prefix(count).enumerated()), id: \.offset) { _, value in
                Text(value).font(.callout.monospaced()).textSelection(.enabled)
            }
        }.tile()
    }

    private var modelPicker: some View {
        let supported = catalog.models.filter { $0.missing.isEmpty && (Runtime.models.contains($0.name) || Mirai.names.contains($0.name) || $0.mlx == true) }
        return VStack(alignment: .leading, spacing: 12) {
            Picker(text("Local model", "Локальная модель"), selection: Binding(
                get: { catalog.gguf?.id ?? (supported.contains(where: { $0.name == catalog.selection }) ? catalog.selection ?? "" : "") },
                set: { value in
                    if let file = catalog.ggufs.first(where: { $0.id == value }) { catalog.selectGGUF(file) }
                    else { catalog.select(value, server: true) }
                })) {
                Text(text("Select…", "Выберите…")).tag("")
                ForEach(catalog.ggufs) { Text($0.title).tag($0.id) }
                ForEach(supported) { Text($0.name).tag($0.name) }
            }.disabled(runtime.child != nil || catalog.busy || catalog.progress != nil)
            if let error = catalog.message { Text(error).foregroundStyle(.orange) }
            Text(text("GGUF models are ready to use after download. MLX requires a local runtime.",
                      "После скачивания модели GGUF готовы к работе. Для MLX нужен локальный движок."))
                .foregroundStyle(.secondary)
            Button(text("Model library", "Библиотека моделей")) { route.page = .models }
        }.tile()
    }

    @ViewBuilder private var content: some View {
        switch route.page {
        case .status: overview
        case .insights: InsightsView(insights: runtime.insights)
        case .server:
            if catalog.hasPowerMode {
                Label(text("Runs on this Mac", "Работает на этом Mac"), systemImage: "cpu").tile()
            } else {
                heading(text("External runtime", "Внешний движок"))
                HStack {
                    Text(runtime.metalTarget(catalog)?.supervised == true ? "ZUN · \(runtime.qwenMode.title)" :
                         runtime.helper == nil ? text("Not connected", "Не подключён") : "ZUN 0.1 · Metal")
                    Spacer()
                    Button(text("Choose app…", "Выбрать приложение…")) { runtime.chooseRuntime(catalog) }.disabled(runtime.child != nil)
                }.tile()
            }
            modelPicker
            profile
            endpoints
        case .network:
            if catalog.optimized {
                LabeledContent("Base URL", value: "http://127.0.0.1:8001/v1").tile()
            } else { apiPanel }
        case .performance:
            profile
            heading(text("Chat defaults", "Параметры чата"))
            VStack(spacing: 15) {
                Stepper(text("Maximum output: ", "Лимит токенов ответа: ") + "\(runtime.limit)", value: $runtime.limit, in: 64...1024, step: 64)
                reasoning
            }.tile()
            heading(text("Memory planning", "Планирование памяти"))
            VStack {
                LabeledContent(text("Inspector budget", "Бюджет для расчёта"), value: memory(Int64(catalog.budget) * gib))
                Slider(value: $catalog.budget, in: 1...Double(catalog.capacity), step: 1)
                Text(text("Estimate only. Runtime temperature, memory and swap limits remain active.",
                          "Только для расчёта. Защита по температуре, памяти и swap действует независимо.")).foregroundStyle(.secondary)
            }.tile()
        case .system:
            if route.visible {
                #if ZUN_WORKSPACE_TEST
                LiveMonitor(catalog: catalog, runtime: runtime, fixture: route.monitorFixture)
                #else
                LiveMonitor(catalog: catalog, runtime: runtime)
                #endif
            }
        case .logs:
            Button(text("Clear events", "Очистить события")) { runtime.events = [] }
            eventList(80)
        case .about: AboutZUN()
        case .workspace:
            if route.visible { WorkspaceDashboard() }
        case .chat, .preferences, .privacy, .models, .modelDetails: EmptyView()
        }
    }

    @ViewBuilder private var apiPanel: some View {
        HStack(spacing: 14) {
            Image(systemName: "terminal").font(.title2)
                .frame(width: 40, height: 40).background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text("OpenAI · Chat Completions").font(.headline)
                Text(text("Chat and apps share one model on this Mac.",
                          "Чат и приложения используют одну модель на этом Mac."))
                    .foregroundStyle(.secondary)
            }
        }.tile()
        if catalog.gguf != nil || catalog.mirai || runtime.apiModel != nil {
            banner
            if let alias = runtime.apiModel {
                if let command = runtime.terminalExample {
                    heading(text("Connect an app", "Подключение приложений"))
                    VStack(spacing: 12) {
                        apiField("Base URL", runtime.clientEndpoint)
                        apiField("Model ID", alias)
                        apiField("API key", "••••••••••••", secret: true)
                        Text(text("The key clears from the clipboard after 60 seconds.",
                                  "Ключ удаляется из буфера обмена через 60 секунд."))
                            .font(.caption).foregroundStyle(.secondary)
                    }.tile()
                    heading(text("Try in Terminal", "Проверка в Терминале"))
                    VStack(alignment: .leading, spacing: 10) {
                        Text(text("Run the command, then copy and paste the API key at the prompt. Input is hidden.",
                                  "Выполните команду, затем скопируйте и вставьте ключ API по запросу. Ввод скрыт."))
                        apiField("curl", command, compact: true)
                    }.tile()
                    Text(text("Idle unloading is paused. Stop the server to revoke access. Each launch creates a new key.",
                              "Автовыгрузка приостановлена. Остановите сервер, чтобы отозвать доступ. При запуске ключ меняется."))
                        .foregroundStyle(.secondary)
                } else {
                    Button(text("Connect other apps", "Подключить другие приложения")) {
                        copied = ""
                        runtime.keepForClients()
                    }.buttonStyle(.borderedProminent)
                    Text(text("Keeps the model loaded until the server stops.",
                              "Отключает выгрузку при простое до остановки сервера.")).foregroundStyle(.secondary)
                }
            }
        } else {
            Text(text("Select a GGUF model and start it here or send a chat message.",
                      "Выберите модель GGUF и запустите её здесь или отправьте сообщение в чате."))
            Button(Page.models.title) { route.page = .models }
        }
    }

    private func apiField(_ title: String, _ value: String, secret: Bool = false, compact: Bool = false) -> some View {
        HStack {
            Text(title).frame(width: 80, alignment: .leading)
            if !compact {
                Text(verbatim: value).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button {
                if secret {
                    runtime.copySessionKey()
                } else {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                }
                copied = title
            } label: {
                Label(copied == title ? text("Copied", "Скопировано") : text("Copy", "Копировать"),
                      systemImage: copied == title ? "checkmark" : "doc.on.doc")
            }.accessibilityLabel(text("Copy ", "Скопировать ") + title)
        }.task(id: copied) {
            guard copied == title else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled && copied == title { copied = "" }
        }
    }

    private var endpoints: some View {
        VStack(spacing: 12) {
            ForEach([runtime.clientEndpoint, runtime.clientEndpoint + "/chat/completions"], id: \.self) { value in
                HStack {
                    Text(value).font(.callout.monospaced()).textSelection(.enabled)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                        copied = value
                    } label: { Image(systemName: copied == value ? "checkmark" : "doc.on.doc") }
                }
            }
        }.tile()
    }

    @ViewBuilder private var profile: some View {
        if runtime.usingFermion {
            LabeledContent(text("Context", "Контекст"), value: runtime.status.context.map { "\($0 / 1024)K" } ?? "—").tile()
        } else if catalog.hasPowerMode {
            LabeledContent(text("Profile", "Профиль")) {
                PowerModeMenu(runtime: runtime, catalog: catalog)
            }.tile()
        } else if runtime.coolHelper(catalog) != nil {
            QwenProfilePicker(runtime: runtime).tile()
        } else {
        Picker(text("Profile", "Профиль"), selection: $runtime.profile) {
            ForEach(Runtime.profiles, id: \.self) { Text($0.capitalized).tag($0) }
        }.pickerStyle(.segmented).disabled(runtime.child != nil).tile()
        }
    }

    private var reasoning: some View {
        let limited = runtime.usingFermion || catalog.mirai
        let selection = runtime.usingFermion ? $runtime.fermionEffort : catalog.mirai ? $runtime.miraiEffort : $runtime.effort
        return Picker(text("Reasoning", "Рассуждения"), selection: selection) {
            if !limited { Text(text("Auto", "Авто")).tag("default") }
            Text(text("Off", "Выключены")).tag("disabled")
            Text(text("Low", "Низкий")).tag("low")
            if !limited { Text(text("Medium", "Средний")).tag("medium") }
            Text(text("High", "Высокий")).tag("high")
            if limited { Text(text("Extra high", "Предельный")).tag("xhigh") }
        }.disabled(runtime.asking)
    }

}
