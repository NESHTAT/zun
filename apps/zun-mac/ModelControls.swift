import SwiftUI

// Display estimates only. Launch and continuous protection always read fresh RAM.
#if ZUN_WORKSPACE_TEST
@MainActor enum PreviewProbe {
    static var reads = 0
    static var available: Int64?
}
#endif

extension View {
    @MainActor
    func previewMemory(while active: Bool, into value: Binding<Int64?>) -> some View {
        task(id: active) { @MainActor in
            guard active else { return }
            while !Task.isCancelled {
                #if ZUN_WORKSPACE_TEST
                PreviewProbe.reads += 1
                let free = PreviewProbe.available ?? estimatedFreeRAM()
                #else
                let free = estimatedFreeRAM()
                #endif
                if value.wrappedValue != free { value.wrappedValue = free }
                do { try await Task.sleep(for: .seconds(5), tolerance: .milliseconds(500)) }
                catch { return }
            }
        }
    }
}

struct ModelBudget: View {
    let option: SmartSelect.Option

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("RAM ≈ " + memory(option.required))
                Spacer(minLength: 4)
                if let reason = option.reason {
                    Label(reason, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                } else if let margin = option.headroom {
                    Text(text("Headroom ≈ ", "Запас ≈ ") + memory(margin))
                }
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            if let free = option.available {
                GeometryReader { area in
                    let short = free < option.required
                    let fraction = CGFloat(min(free, option.required)) / CGFloat(max(free, option.required))
                    ZStack(alignment: .leading) {
                        Rectangle().fill(short ? Color.orange : .primary.opacity(0.09))
                        Rectangle().fill(short ? Color.primary.opacity(0.2) : .green)
                            .frame(width: area.size.width * fraction)
                            .background(.background)
                    }.clipShape(Capsule())
                }.frame(height: 4).accessibilityHidden(true)
            }
        }.accessibilityElement(children: .combine)
    }
}

struct SessionStrip: View {
    let totals: Totals
    let peak: Float?

    var body: some View {
        HStack(spacing: 8) {
            metric(text("Requests", "Запросы"), totals.requests.formatted())
            Divider()
            metric(text("Output tokens", "Токенов ответа"), totals.generated.formatted())
            if let peak {
                Divider()
                metric(text("GPU peak", "Пик GPU"), peak.formatted(.number.precision(.fractionLength(1))) + " °C")
            }
        }.fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 7).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.callout.weight(.medium)).monospacedDigit()
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }.lineLimit(1).minimumScaleFactor(0.78).frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore).accessibilityLabel(title).accessibilityValue(value)
    }
}

struct AnswerMetrics: View {
    let info: AnswerInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(text("Reply statistics", "Статистика ответа"), systemImage: "chart.bar")
                .font(.callout.weight(.medium)).foregroundStyle(.primary)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                ForEach(info.rows, id: \.label) { row in
                    GridRow {
                        Text(row.label).foregroundStyle(.secondary)
                        Text(row.value).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                }
            }
            if info.image { Text(info.photoNote).fixedSize(horizontal: false, vertical: true) }
        }
        .font(.callout)
        .frame(maxWidth: 276).padding(14)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 15))
    }
}

struct PowerModeMenu: View {
    @ObservedObject var runtime: Runtime
    @ObservedObject var catalog: Catalog
    @AppStorage("studioMode") private var selected: SmartSelect.Mode = .auto

    var body: some View {
        let current = runtime.activeMode ?? selected
        let running = runtime.child != nil
        let title = text("Power profile", "Профиль нагрузки")
        Menu {
            Picker(title, selection: $selected) {
                ForEach(SmartSelect.Mode.allCases, id: \.self) { mode in
                    Text(mode.compactTitle).tag(mode)
                }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                ChatGlyph(.gauge)
                Text(current.compactTitle).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .frame(width: 94, height: 38)
            .background(.primary.opacity(0.045), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel(title).accessibilityValue(current.compactTitle)
        .help(running ? text("Stop the model to change mode", "Для смены режима выгрузите модель") :
                text("Shared by chat, browser and menu bar", "Общий режим для чата, браузера и меню"))
        .disabled(running || runtime.asking || runtime.pendingQuestion != nil || catalog.progress != nil)
    }
}

// A one-shot warmup, never a queued prompt. Reuse normal engine admission at launch.
struct LaunchWait: Identifiable {
    enum Decision { case wait, cancel, launch }
    enum Target: Equatable {
        case desktop(context: Int)
        case workspace(engine: WorkspaceEngine, context: Int, mode: String)
    }
    let id = UUID()
    let selection: UUID
    let target: Target
    let required: Int64
    let expires: ContinuousClock.Instant
    private var confirmations = 0

    func deferredWarmup(_ state: WorkspaceMenu.Snapshot, now: ContinuousClock.Instant = .now) -> WorkspaceChat.DeferredWarmup? {
        guard case let .workspace(engine, context, mode) = target,
              confirmations == 2, now < expires, state.launchTarget == target, state.canLoad,
              let memory = state.launchMemory, memory.required == required, memory.available >= required else { return nil }
        return .init(engine: engine, context: context, mode: mode)
    }

    init(selection: UUID, target: Target, required: Int64, now: ContinuousClock.Instant = .now) {
        self.selection = selection
        self.target = target
        self.required = required
        expires = now + .seconds(900)
    }

    mutating func sample(_ available: Int64?, selection: UUID, eligible: Bool,
                         now: ContinuousClock.Instant = .now) -> Decision {
        guard selection == self.selection, eligible, required > 0, now < expires,
              let available, available >= 0 else { return .cancel }
        confirmations = available >= required ? confirmations + 1 : 0
        return confirmations == 2 ? .launch : .wait
    }
}

private struct AppMemoryList: View {
    struct Entry: Identifiable {
        let app: NSRunningApplication
        let name: String
        let bytes: Int64
        var id: pid_t { app.processIdentifier }
    }

    @ViewState private var entries: [Entry] = []
    @ViewState private var failed = false

    private func refresh() {
        failed = false
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> Entry? in
            guard app.activationPolicy == .regular, app.processIdentifier != own,
                  !app.isTerminated, let name = app.localizedName,
                  let bytes = processFootprint(app.processIdentifier) else { return nil }
            return Entry(app: app, name: name, bytes: bytes)
        }
        entries = Array(apps.sorted { $0.bytes > $1.bytes }.prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(text("Other apps", "Другие приложения")).fontWeight(.medium)
                Spacer()
                Button(text("Refresh", "Обновить"), action: refresh).buttonStyle(.link)
            }
            ForEach(entries) { entry in
                Button {
                    if entry.app.isTerminated || !entry.app.activate(options: []) {
                        refresh()
                        failed = true
                    }
                } label: {
                    HStack {
                        Text(entry.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(memory(entry.bytes)).monospacedDigit().foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.forward").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(text("Switch to ", "Перейти в ") + entry.name)
            }
            if failed {
                Text(text("Could not switch to that app.", "Не удалось перейти в приложение."))
                    .foregroundStyle(.orange)
            }
            Text(entries.isEmpty ?
                 text("No readings available. Check Activity Monitor.", "Нет данных. Откройте «Мониторинг системы».") :
                 text("Main processes only. Memory freed on quit may differ.",
                      "Только основные процессы. При выходе может освободиться другой объём памяти."))
                .font(.caption).foregroundStyle(.secondary)
        }.onAppear(perform: refresh)
    }
}

struct MiraiMemoryCard: View {
    let available: Int64?
    var threshold = Mirai.minimumAvailable
    var context = 131072
    var waiting = false
    var toggleWait: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var showHelp = false

    private func deficit(_ bytes: Int64) -> String {
        if bytes < gib {
            return "\((bytes + (1 << 20) - 1) >> 20)" + text(" MiB", " МиБ")
        }
        return (Double(bytes) / Double(gib)).formatted(.number.precision(.fractionLength(2)).rounded(rule: .up))
            + text(" GiB", " ГиБ")
    }

    private var monitor: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Metal · " + (context == 1048576 ? "1M" : "\(context / 1024)K"), systemImage: "cpu")
                    .fontWeight(.medium)
                Spacer()
                if let available {
                    let value = (Double(available) / Double(gib)).formatted(.number.precision(.fractionLength(2)).rounded(rule: .down))
                    Text(value + " / " + memory(threshold)).monospacedDigit()
                }
            }
            if let available {
                let short = available < threshold
                GeometryReader { geo in
                    Capsule().fill(.primary.opacity(0.09)).overlay(alignment: .leading) {
                        Capsule().fill(short ? Color.orange : .green)
                            .frame(width: geo.size.width * CGFloat(min(max(0, available), threshold)) / CGFloat(threshold))
                            .animation(reduced ? nil : .easeOut(duration: 0.25), value: available)
                    }
                }.frame(height: 5)
                    .accessibilityLabel(text("Available memory for launch", "Доступно памяти для запуска"))
                HStack {
                    Label(short ? text("Free up ", "Освободите ") + deficit(threshold - available) :
                            text("Memory available", "Памяти достаточно"),
                          systemImage: short ? "memorychip" : "checkmark.circle")
                        .foregroundStyle(short ? Color.orange : .secondary)
                    Spacer()
                    if short {
                        Button(text("How?", "Как освободить?")) { showHelp.toggle() }
                            .buttonStyle(.link)
                            .popover(isPresented: $showHelp) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(text("Memory for Qwen4", "Память для Qwen4")).font(.headline)
                                    Text(text("Save your work, then quit unused apps with ⌘Q. ZUN already counts an estimate of reclaimable file cache.",
                                              "Сохраните работу и закройте ненужные приложения через ⌘Q. ZUN уже учитывает часть файлового кеша, которую macOS может освободить."))
                                    Divider()
                                    AppMemoryList()
                                    if let monitor {
                                        Button(text("Open Activity Monitor", "Открыть «Мониторинг системы»")) {
                                            showHelp = false
                                            NSWorkspace.shared.openApplication(at: monitor, configuration: .init())
                                        }
                                    }
                                }.font(.callout).fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 296)
                            }
                    } else {
                        Text(text("Launch threshold", "Порог запуска")).foregroundStyle(.secondary)
                    }
                }
                if let toggleWait, short || waiting {
                    Button(action: toggleWait) {
                        Label(waiting ? text("Waiting for memory · Cancel", "Жду память · Отменить") :
                                    text("Start when memory is available", "Запустить, когда хватит памяти"),
                              systemImage: waiting ? "xmark.circle" : "clock")
                            .frame(maxWidth: .infinity)
                    }.controlSize(.small)
                    Text(text("Up to 15 min with chat open. Your draft stays unsent.",
                              "До 15 минут с открытым чатом. Черновик не отправится."))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Text(text("Memory estimate unavailable", "Оценка памяти недоступна")).foregroundStyle(.secondary)
            }
        }
        .font(.caption).padding(14).frame(maxWidth: 350)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}
