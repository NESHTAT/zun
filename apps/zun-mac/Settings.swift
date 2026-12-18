import SwiftUI

// Use the property wrapper on Command Line Tools without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

enum Page: String, CaseIterable {
    case status, server, network, performance, system, logs, appearance, chat, models
    var title: String {
        switch self {
        case .status: text("Status", "Статус")
        case .server: text("Server", "Сервер")
        case .network: text("Network", "Сеть")
        case .performance: text("Performance", "Производительность")
        case .system: text("System", "Система")
        case .logs: text("Logs", "Логи")
        case .appearance: text("Appearance", "Внешний вид")
        case .chat: text("Chat with ZUN", "Чат с ZUN")
        case .models: text("Models", "Модели")
        }
    }
    var symbol: String {
        switch self {
        case .status: "gauge.with.dots.needle.50percent"
        case .server: "server.rack"
        case .network: "globe"
        case .performance: "bolt.fill"
        case .system: "waveform.path.ecg"
        case .logs: "scroll"
        case .appearance: "paintbrush"
        case .chat: "bubble.left.and.bubble.right"
        case .models: "cube"
        }
    }
}

@MainActor final class Route: ObservableObject {
    @Published var visible = false
    @Published var page = Page.status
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
    stats.prompt == 0 ? "—" : String(format: "%.1f%%", 100 * Double(stats.cached) / Double(stats.prompt))
}

struct ServiceSummary: View {
    @ObservedObject var runtime: Runtime
    var body: some View {
        VStack(spacing: 10) {
            heading(runtime.local == nil ? text("Server", "Сервер") : "ZUN · Metal")
            StatRow("ZUN", value: runtime.label)
            StatRow(text("Tokens returned", "Выдано токенов"), value: runtime.status.returned_tokens?.formatted() ?? "—")
            Divider()
            heading(text("Studio chat · session", "Чат Studio · сессия"))
            StatRow(text("Requests", "Запросы"), value: runtime.session.requests.formatted())
            StatRow(text("Input", "Вход"), value: runtime.session.prompt.formatted())
            StatRow(text("Output", "Выход"), value: runtime.session.generated.formatted())
            StatRow(text("Cache hit rate", "Эффективность кеша"), value: percent(runtime.session))
        }.monospacedDigit()
    }
}

struct SettingsWindow: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    @ObservedObject var route: Route
    @AppStorage("appearance") private var theme = "system"
    @ViewState private var lifetime = false
    @ViewState private var confirmReset = false
    @ViewState private var copied = ""

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(text("Search settings", "Поиск настроек"), text: $route.search)
                        .textFieldStyle(.plain)
                    if !route.search.isEmpty {
                        Button { route.search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }.padding(7).background(.primary.opacity(0.09), in: Capsule())
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        group(text("Server", "Сервер"), [.status, .server, .network, .performance, .system, .logs])
                        group(text("Application", "Приложение"), [.appearance, .chat])
                        group(text("Library", "Библиотека"), [.models])
                    }
                }
            }.padding(.horizontal, 12).padding(.top, 50).frame(width: 218).background(.bar)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(route.page.title).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 22).frame(height: 54)
                if route.page == .models {
                    LibraryView(catalog: catalog)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            if [.status, .server].contains(route.page) || (route.page == .chat && runtime.child != nil) { banner }
                            if !runtime.problem.isEmpty {
                                Label(runtime.problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            }
                            content
                        }.padding(.horizontal, 18).padding(.bottom, 22).frame(maxWidth: .infinity, alignment: .leading)
                    }.id(route.page)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 910, minHeight: 610)
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea()
        .onAppear { applyTheme() }
        .onChange(of: theme) { applyTheme() }
    }

    private func applyTheme() {
        NSApp.appearance = theme == "system" ? nil : NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
    }

    @ViewBuilder private func group(_ name: String, _ pages: [Page]) -> some View {
        let matches = pages.filter { route.search.isEmpty || $0.title.localizedCaseInsensitiveContains(route.search) }
        if !matches.isEmpty {
            Text(name).font(.caption.bold()).foregroundStyle(.secondary).padding(.leading, 7).padding(.top, 12)
            ForEach(matches, id: \.self) { page in
                Button { route.page = page } label: {
                    HStack(spacing: 9) {
                        Image(systemName: page.symbol).frame(width: 18)
                        Text(page.title).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(.primary.opacity(route.page == page ? 0.19 : 0), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private var banner: some View {
        HStack(spacing: 12) {
            Image(nsImage: fox).resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("ZUN Studio").font(.title2.bold())
                    Text(runtime.label).font(.caption.bold()).padding(.horizontal, 9).padding(.vertical, 4)
                        .background((runtime.ready ? Color.green : Color.secondary).opacity(0.2), in: Capsule())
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
                Button(runtime.helper == nil ? text("Connect runtime…", "Подключить движок…") : text("Choose model", "Выбрать модель")) {
                    if runtime.helper == nil { runtime.chooseRuntime() } else { route.page = .server }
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
                heading(text("Studio chat statistics", "Статистика чата Studio"))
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
                metric(text("Cached", "Из кеша"), hasData ? totals.cached.formatted() : "—")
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
                    LabeledContent("Inkling Mini · ZUN Q4", value: runtime.label)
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
                    Text(text("No model loaded by Studio", "В Studio нет загруженных моделей"))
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
        let supported = catalog.models.filter { $0.missing.isEmpty && Runtime.models.contains($0.name) }
        return VStack(alignment: .leading, spacing: 12) {
            Picker(text("Local model", "Локальная модель"), selection: Binding(
                get: { supported.contains(where: { $0.name == catalog.selection }) ? catalog.selection ?? "" : "" },
                set: { catalog.select($0) })) {
                Text(text("Select…", "Выберите…")).tag("")
                ForEach(supported) { Text($0.name).tag($0.name) }
            }.disabled(runtime.child != nil)
            if let error = catalog.message { Text(error).foregroundStyle(.orange) }
            Text(text("ZUN 0.1 supports Inkling 2 Mini ZUN Q4 and Qwen4 35B A3B Mirai-M. Start is manual.",
                      "ZUN 0.1 поддерживает Inkling 2 Mini ZUN Q4 и Qwen4 35B A3B Mirai-M. Запуск только вручную."))
                .foregroundStyle(.secondary)
            Button(text("Model library", "Библиотека моделей")) { route.page = .models }
        }.tile()
    }

    @ViewBuilder private var content: some View {
        switch route.page {
        case .status: overview
        case .server:
            heading(text("External runtime", "Внешний движок"))
            HStack {
                Text(runtime.helper == nil ? text("Not connected", "Не подключён") : "ZUN 0.1 · Metal")
                Spacer()
                Button(text("Choose app…", "Выбрать приложение…")) { runtime.chooseRuntime() }.disabled(runtime.child != nil)
            }.tile()
            modelPicker
            profile
            endpoints
        case .network:
            heading(text("Loopback only", "Только на этом Mac"))
            LabeledContent(text("Listen address", "Адрес прослушивания"), value: "127.0.0.1:8003").tile()
            endpoints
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
            if route.visible { SystemStats().tile() }
        case .logs:
            Button(text("Clear events", "Очистить события")) { runtime.events = [] }
            eventList(80)
        case .appearance:
            Picker(text("Theme", "Тема"), selection: $theme) {
                Text(text("System", "Системная")).tag("system")
                Text(text("Light", "Светлая")).tag("light")
                Text(text("Dark", "Тёмная")).tag("dark")
            }.pickerStyle(.segmented).tile()
        case .chat: conversation
        case .models: EmptyView()
        }
    }

    private var endpoints: some View {
        VStack(spacing: 12) {
            ForEach([Runtime.endpoint, Runtime.endpoint + "/chat/completions"], id: \.self) { value in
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

    private var profile: some View {
        Picker(text("Profile", "Профиль"), selection: $runtime.profile) {
            ForEach(Runtime.profiles, id: \.self) { Text($0.capitalized).tag($0) }
        }.pickerStyle(.segmented).disabled(runtime.child != nil).tile()
    }

    private var reasoning: some View {
        Picker(text("Reasoning", "Рассуждения"), selection: $runtime.effort) {
            Text(text("Auto", "Авто")).tag("default")
            Text(text("Off", "Выключены")).tag("disabled")
            Text(text("Low", "Низкий")).tag("low")
            Text(text("Medium", "Средний")).tag("medium")
            Text(text("High", "Высокий")).tag("high")
        }.disabled(runtime.asking)
    }

    private var transcript: some View {
        ForEach(runtime.messages) { turn in
            VStack(alignment: .leading, spacing: 8) {
                heading(turn.role == "user" ? text("You", "Вы") : "ZUN")
                Text(verbatim: turn.content).textSelection(.enabled)
            }.tile()
        }
    }

    @ViewBuilder private var conversation: some View {
        if runtime.ready {
            HStack {
                reasoning
                Button(text("New chat", "Новый чат")) { runtime.clearChat() }
            }
            transcript
            HStack {
                TextField(text("Message", "Сообщение"), text: $runtime.draft, axis: .vertical)
                    .lineLimit(1...6).disabled(runtime.asking)
                if runtime.asking { ProgressView().controlSize(.small) }
                Button(text("Send", "Отправить")) { runtime.send() }
                    .keyboardShortcut(.return, modifiers: .command).disabled(runtime.asking || runtime.draft.isEmpty)
            }.tile()
        } else if runtime.child == nil || runtime.local != nil {
            localConversation
        } else {
            Text(runtime.label)
        }
    }

    @ViewBuilder private var localConversation: some View {
        HStack(spacing: 12) {
            Image(nsImage: fox).resizable().frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text("Inkling Mini · ZUN Q4").font(.title2.weight(.medium))
                Text(text("Built-in Metal engine · Experimental", "Встроенное ядро Metal · Эксперимент"))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if runtime.child == nil && !runtime.messages.isEmpty {
                Button(text("New chat", "Новый чат")) { runtime.clearChat(); runtime.problem = "" }
            }
        }
        transcript
        if !runtime.localNote.isEmpty {
            Text(runtime.localNote).font(.callout.monospacedDigit()).textSelection(.enabled)
        }
        if runtime.child == nil && !runtime.messages.isEmpty {
            Text(text("Session ended. Start a new chat to continue.", "Сессия завершена. Чтобы продолжить, начните новый чат."))
                .foregroundStyle(.secondary)
        } else if runtime.local != nil || runtime.canChatLocally(catalog) {
            VStack(alignment: .leading, spacing: 12) {
                Text(runtime.messages.isEmpty
                     ? text("Two short questions · 8 tokens per answer including controls · No reasoning",
                            "Два коротких вопроса · 8 токенов на ответ со служебными маркерами · Без рассуждений")
                     : text("Send a follow-up within 60 seconds.", "Задайте второй вопрос в течение 60 секунд."))
                    .font(.callout).foregroundStyle(.secondary)
                TextField(text("Short question", "Короткий вопрос"), text: $runtime.draft)
                    .textFieldStyle(.roundedBorder).controlSize(.large).disabled(runtime.asking)
                HStack {
                    if runtime.asking {
                        ProgressView().controlSize(.small)
                        Text(runtime.label).foregroundStyle(.secondary)
                    } else if runtime.local == nil {
                        Button(text("Check without GPU", "Проверить без GPU")) { runtime.sendLocal(catalog, check: true) }
                            .disabled(runtime.draft.isEmpty)
                    }
                    Spacer()
                    Button(text("Send", "Отправить")) { runtime.sendLocal(catalog) }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent).tint(.orange)
                        .disabled(!runtime.canChatLocally(catalog) || runtime.asking || runtime.draft.isEmpty)
                }
            }.tile()
        } else {
            if catalog.busy { ProgressView().controlSize(.small) }
            if let error = catalog.message { Text(error).foregroundStyle(.orange) }
            Button(text("Select Inkling Mini", "Выбрать Inkling Mini")) {
                if catalog.models.contains(where: { $0.name == Runtime.models[0] && $0.missing.isEmpty }) {
                    catalog.select(Runtime.models[0])
                } else { route.page = .models }
            }.disabled(catalog.busy)
        }
        if runtime.child == nil {
            Button(text("External server settings…", "Настройки внешнего сервера…")) { route.page = .server }
                .buttonStyle(.link)
        }
    }
}
