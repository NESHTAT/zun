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
                if state?.guard == nil { issue = "Команда недоступна. Проверьте состояние сервера и повторите." }
            }
        }
    }

    private func card(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }.tile()
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZunFox(size: 38, mood: state?.busy == true ? .working : state == nil ? .idle : .ready)
                .foregroundStyle(state == nil ? Color.secondary : .orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(state != nil ? "Сервер работает" : checked ? "Сервер недоступен" : "Подключение…")
                    .font(.chat(16, weight: .semibold))
                Text(state?.status ?? "Локальный API · :8001").font(.chat(12)).foregroundStyle(.secondary)
            }
            Spacer()
            if state != nil && !chat.ownsServer {
                Text("Внешний сервер").foregroundStyle(.secondary)
            } else {
                let online = state != nil
                let power = online ? "Выключить сервер" : "Включить сервер"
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
                    .accessibilityLabel(power).help(busy ? "Дождитесь окончания генерации" : power)
            }
        }.controlSize(.large).tile()
    }

    private func model(_ current: WorkspaceMenu.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Qwen4 35B · ZUN Metal", systemImage: "cube").font(.headline)
                Spacer()
                Button(current.ready ? "Выгрузить" : "Загрузить") { command(current.ready ? "stop" : "warmup") }
                    .disabled(!current.canLoad && !current.canUnload)
            }
            Text(current.limits).font(.caption).foregroundStyle(.secondary)
            if let reason = current.guard { Text(reason).foregroundStyle(.orange) }
            Divider()
            HStack {
                Picker("Профиль", selection: Binding(get: { current.mode }, set: { command("mode", ["mode":$0]) })) {
                    Text("Авто").tag("auto")
                    Text("Тихий").tag("quiet")
                    Text("Баланс").tag("balanced")
                    Text("Максимум").tag("max")
                }
                Picker("Контекст чата", selection: Binding(get: { current.window ?? 131072 }, set: { command("window", ["window":$0]) })) {
                    ForEach([32,64,128,256,512,1024], id:\.self) { k in
                        Text(k == 1024 ? "1M · эксперимент" : "\(k)K").tag(k * 1024)
                    }
                }
            }
            Picker("Выгрузка при простое", selection: Binding(get: { current.idle_minutes ?? 15 }, set: { command("idle", ["minutes":$0]) })) {
                ForEach([5,15,30,60], id:\.self) { Text("\($0) мин").tag($0) }
                Text("Держать в памяти").tag(0)
            }
            Text("Смена профиля выгружает модель. Контекст чата не меняет лимиты клиентов API.")
                .font(.caption).foregroundStyle(.secondary)
        }.disabled(current.busy || updating).tile()
    }

    @ViewBuilder private func usage(_ current: WorkspaceMenu.Snapshot) -> some View {
        HStack {
            Text("Статистика API").font(.headline)
            Spacer()
            Picker("Период", selection: $lifetime) {
                Text("Сеанс").tag(false)
                Text("Всё время").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 190)
        }
        if let counts = lifetime ? current.totals : current.session {
            HStack {
                card("Запросы", counts.requests.formatted())
                card("Токены входа", counts.measured > 0 ? counts.prompt.formatted() : "—")
                card("Токены ответа", counts.measured > 0 ? counts.completion.formatted() : "—")
            }
            Text("С данными о токенах: \(counts.measured) из \(counts.requests) · Активно: \(current.active ?? 0) · В очереди: \(current.waiting ?? 0)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            if let state {
                HStack {
                    card("Память модели", state.ram.map { String(format:"%.1f ГиБ",$0) } ?? "—")
                    card("Доступно", String(format:"%.1f ГиБ",state.free))
                    card("GPU", state.gpu.map { String(format:"%.0f °C",$0) } ?? "—")
                    card("Ответ в чате", state.speed.map { String(format:"%.1f ток/с",$0) } ?? "—")
                }
                model(state)
                usage(state)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Подключения · только этот Mac").font(.headline)
                    ForEach(["http://127.0.0.1:8001/v1","http://127.0.0.1:8001/health"], id:\.self) { url in
                        HStack {
                            Text(url).font(.callout.monospaced()).textSelection(.enabled)
                            Spacer()
                            Button(copied == url ? "Скопировано" : "Копировать") {
                                NSPasteboard.general.clearContents()
                                if NSPasteboard.general.setString(url, forType:.string) { copied = url }
                            }
                        }
                    }
                    HStack {
                        Button("Веб-чат") { chat.open(browser:true) }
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
