import SwiftUI

// Display estimates only. Launch and continuous protection always read fresh RAM.
#if ZUN_WORKSPACE_TEST
@MainActor enum PreviewProbe {
    static var reads = 0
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
                #endif
                let free = estimatedFreeRAM()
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

struct MiraiMemoryCard: View {
    let available: Int64?
    private let threshold = Mirai.minimumAvailable

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Metal · 128K", systemImage: "cpu").fontWeight(.medium)
                Spacer()
                if let available {
                    Text(memory(available) + " / " + memory(threshold)).monospacedDigit()
                }
            }
            if let available {
                let short = available < threshold
                GeometryReader { geo in
                    Capsule().fill(.primary.opacity(0.09)).overlay(alignment: .leading) {
                        Capsule().fill(short ? Color.orange : .green)
                            .frame(width: geo.size.width * CGFloat(min(max(0, available), threshold)) / CGFloat(threshold))
                    }
                }.frame(height: 5)
                    .accessibilityLabel(text("Available memory for launch", "Доступно памяти для запуска"))
                HStack {
                    Label(short ? text("Free up ", "Освободите ") + memory(max(threshold - available, gib / 100)) :
                            text("Memory available", "Памяти достаточно"),
                          systemImage: short ? "memorychip" : "checkmark.circle")
                        .foregroundStyle(short ? Color.orange : .secondary)
                    Spacer()
                    Text(text("Launch threshold", "Порог запуска")).foregroundStyle(.secondary)
                }
            } else {
                Text(text("Memory estimate unavailable", "Оценка памяти недоступна")).foregroundStyle(.secondary)
            }
        }
        .font(.caption).padding(14).frame(maxWidth: 350)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }
}
