import SwiftUI

@MainActor
struct WorkspaceDashboard: View {
    private let chat = WorkspaceChat.shared
    @ViewState private var state: WorkspaceMenu.Snapshot?
    @ViewState private var lifetime = false
    @ViewState private var updating = false
    @ViewState private var issue = ""
    @ViewState private var checked = false
    @ViewState private var copied = ""

    private func refresh() async {
        do {
            state = try await chat.snapshot()
        } catch { if !Task.isCancelled { state = nil } }
        checked = true
    }

    private func command(_ op: String, _ values: [String:Any] = [:]) {
        guard !updating else { return }
        updating = true
        issue = ""
        Task {
            defer { updating = false }
            do {
                if op == "shutdown" {
                    try await chat.stopServer()
                    state = nil
                } else {
                    _ = try await chat.control(op, parameters: values)
                    await refresh()
                }
            } catch {
                await refresh()
                if state?.guard == nil {
                    issue = text("Command unavailable. Check the server and try again.",
                                 "Команда недоступна. Проверьте состояние сервера и повторите.")
                }
            }
        }
    }

    private func card(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.chat(12)).foregroundStyle(.primary.opacity(0.75))
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.tile().accessibilityElement(children: .combine)
    }

    private func readings(_ current: WorkspaceMenu.Snapshot) -> some View {
        let column = GridItem(.flexible(), spacing: 10, alignment: .topLeading)
        func number(_ value: Double?, unit: String, digits: Int = 1) -> String {
            guard let value, value.isFinite, value >= 0 else { return "—" }
            return value.formatted(.number.precision(.fractionLength(digits))) + " " + unit
        }
        let gib = text("GiB", "ГиБ")
        let speed = current.ready && (current.speed ?? 0) > 0 ? current.speed : nil
        return ViewThatFits(in: .horizontal) {
            ForEach([4, 2], id: \.self) { count in
                LazyVGrid(columns: Array(repeating: column, count: count), spacing: 10) {
                    card(text("Model RAM", "Память модели"), number(current.ready ? current.ram : nil, unit: gib))
                    card(text("Available RAM", "Доступно ОЗУ"), number(current.free, unit: gib))
                    card(text("GPU temperature", "Температура GPU"), number(current.gpu, unit: "°C", digits: 0))
                    card(text("Last reply", "Последний ответ"), number(speed, unit: text("tok/s", "ток/с")))
                        .help(text("Last decode speed reported by the loaded engine.",
                                   "Скорость генерации последнего ответа по данным загруженного движка."))
                }.frame(minWidth: count == 4 ? 640 : 0)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZunFox(size: 38, mood: state?.busy == true ? .working : state == nil ? .idle : .ready)
                .foregroundStyle(state == nil ? Color.secondary : .orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(state != nil ? text("Server running", "Сервер работает") : checked ?
                     text("Server unavailable", "Сервер недоступен") : text("Connecting…", "Подключение…"))
                    .font(.chat(16, weight: .semibold))
                Text(state?.status ?? text("Local API · :8001", "Локальный API · :8001"))
                    .font(.chat(12)).foregroundStyle(.primary.opacity(0.75))
            }
            Spacer()
            if state != nil && !chat.ownsServer {
                Text(text("External server", "Внешний сервер")).foregroundStyle(.primary.opacity(0.75))
            } else {
                let online = state != nil
                let power = online ? text("Stop server", "Выключить сервер") : text("Start server", "Включить сервер")
                let busy = state?.busy == true || (state?.waiting ?? 0) > 0
                Button {
                    if online { command("shutdown") }
                    else { issue = ""; chat.open(serverOnly: true) }
                } label: {
                    Image(systemName: "power").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(online ? Color.white : .primary)
                        .frame(width: 34, height: 34)
                        .background(online ? Color.orange : .primary.opacity(0.09), in: Circle())
                        .contentShape(Circle())
                }.buttonStyle(.plain).disabled(!checked || busy || updating)
                    .accessibilityLabel(power).help(busy ? text("Wait for generation to finish", "Дождитесь окончания генерации") : power)
            }
        }.controlSize(.large).tile()
    }

    private func model(_ current: WorkspaceMenu.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Qwen4 35B · A3B", systemImage: "cube").font(.headline)
                Spacer()
                Button(current.ready ? text("Unload", "Выгрузить") : text("Load", "Загрузить")) { command(current.ready ? "stop" : "warmup") }
                    .disabled(!current.canLoad && !current.canUnload)
            }
            Text(current.contextLabel).font(.chat(12)).foregroundStyle(.primary.opacity(0.75))
            if let reason = current.guard { Text(reason).foregroundStyle(.orange) }
            Divider()
            WorkspaceEngineMenu(state: current, action: command, expanded: true, showsModelRAM: false)
            Picker(text("Unload after inactivity", "Выгрузка при простое"), selection: Binding(get: { current.idle_minutes ?? 15 }, set: { command("idle", ["minutes":$0]) })) {
                ForEach([5,15,30,60], id:\.self) { Text("\($0)" + text(" min", " мин")).tag($0) }
                Text(text("Keep loaded", "Держать в памяти")).tag(0)
            }
            Text(text("Chat context does not change API client limits.", "Контекст чата не меняет лимиты клиентов API."))
                .font(.chat(12)).foregroundStyle(.primary.opacity(0.75))
        }.disabled(current.busy || updating).tile()
    }

    @ViewBuilder private func usage(_ current: WorkspaceMenu.Snapshot) -> some View {
        HStack {
            Text(text("API usage", "Статистика API")).font(.headline)
            Spacer()
            Picker(text("Period", "Период"), selection: $lifetime) {
                Text(text("Session", "Сеанс")).tag(false)
                Text(text("All time", "Всё время")).tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 190)
        }
        let counts = lifetime ? current.totals : current.session
        HStack {
            card(text("Requests", "Запросы"), counts?.requests.formatted() ?? "—")
            card(text("Input tokens", "Токены входа"), counts.flatMap { $0.measured > 0 ? $0.prompt.formatted() : nil } ?? "—")
            card(text("Output tokens", "Токены ответа"), counts.flatMap { $0.measured > 0 ? $0.completion.formatted() : nil } ?? "—")
        }
        if let counts {
            Text(text("Token counts available for \(counts.measured) of \(counts.requests) requests",
                      "С данными о токенах: \(counts.measured) из \(counts.requests)"))
                .font(.chat(12)).foregroundStyle(.primary.opacity(0.75))
        }
        let active = current.active?.formatted() ?? "—"
        let waiting = current.waiting?.formatted() ?? "—"
        Text(text("Now · Active: \(active) · Queued: \(waiting)", "Сейчас · Активно: \(active) · В очереди: \(waiting)"))
            .font(.chat(12)).monospacedDigit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            if let state {
                readings(state)
                model(state)
                usage(state)
                VStack(alignment: .leading, spacing: 12) {
                    Text(text("Connections · this Mac only", "Подключения · только этот Mac")).font(.headline)
                    ForEach(["http://127.0.0.1:8001/v1","http://127.0.0.1:8001/health"], id:\.self) { url in
                        HStack {
                            Text(url).font(.callout.monospaced()).textSelection(.enabled)
                            Spacer()
                            Button(copied == url ? text("Copied", "Скопировано") : text("Copy", "Копировать")) {
                                NSPasteboard.general.clearContents()
                                if NSPasteboard.general.setString(url, forType:.string) { copied = url }
                            }
                        }
                    }
                    HStack {
                        Button(text("Web chat", "Веб-чат")) { chat.open(browser:true) }
                        Button("OpenCode") { command("opencode") }
                        Button("Hermes") { command("hermes") }
                    }
                }.tile().task(id: copied) {
                    guard !copied.isEmpty else { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    copied = ""
                }
            }
        }.task {
            while !Task.isCancelled {
                if !updating { await refresh() }
                do { try await Task.sleep(for:.seconds(3)) } catch { break }
            }
        }
    }
}
