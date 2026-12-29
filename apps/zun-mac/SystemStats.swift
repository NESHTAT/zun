import SwiftUI
import IOKit
import Darwin

private func property(_ node: io_object_t, _ name: String) -> Any? {
    IORegistryEntryCreateCFProperty(node, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

struct Processor {
    let active: UInt64
    let total: UInt64

    static func sample() -> [Processor] { Snapshot.cpu() }

    static func utilization(from start: [Processor], to end: [Processor]) -> Double? {
        guard !start.isEmpty, start.count == end.count else { return nil }
        var busy = 0.0, ticks = 0.0
        for (a, b) in zip(start, end) {
            guard b.active >= a.active, b.total >= a.total,
                  b.active - a.active <= b.total - a.total else { return nil }
            busy += Double(b.active - a.active)
            ticks += Double(b.total - a.total)
        }
        return ticks > 0 ? busy / ticks : nil
    }
}

private struct Snapshot {
    static let clusters: [Int: String] = {
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard root != 0 else { return [:] }
        defer { IOObjectRelease(root) }
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, "IODeviceTree", &iter) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iter) }
        var result: [Int: String] = [:]
        while case let node = IOIteratorNext(iter), node != 0 {
            defer { IOObjectRelease(node) }
            guard let index = property(node, "logical-cpu-id") as? Int,
                  let type = property(node, "cluster-type") as? Data, let byte = type.first else { continue }
            result[index] = String(UnicodeScalar(byte))
        }
        return result
    }()

    static func cpu() -> [Processor] {
        var count: natural_t = 0
        var data: processor_info_array_t?
        var length: mach_msg_type_number_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &count, &data, &length) == KERN_SUCCESS,
              let data else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: data), vm_size_t(length) * 4) }
        guard length >= count * 4 else { return [] }
        return (0..<Int(count)).map { i in
            let ticks = (0..<4).map { UInt64(UInt32(bitPattern: data[i * 4 + $0])) }
            let total = ticks.reduce(0, +)
            return Processor(active: total - ticks[Int(CPU_STATE_IDLE)], total: total)
        }
    }

    static func gpu() -> (Double?, Int64?) {
        let node = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard node != 0 else { return (nil, nil) }
        defer { IOObjectRelease(node) }
        let stats = property(node, "PerformanceStatistics") as? [String: NSNumber]
        return (stats?["Device Utilization %"]?.doubleValue, stats?["In use system memory"]?.int64Value)
    }

}

struct StatRow: View {
    let title: String
    let value: String

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).monospacedDigit()
        }
    }
}

private struct Trace: View {
    let values: [[Double]]
    let colors: [Color]
    var body: some View {
        Canvas { context, size in
            for (line, color) in zip(values, colors) {
                var path = Path()
                for (i, n) in line.enumerated() {
                    let point = CGPoint(x: size.width * CGFloat(i) / CGFloat(max(1, line.count - 1)),
                                        y: size.height * (1 - min(100, max(0, n)) / 100))
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(color), lineWidth: 1.4)
            }
        }.frame(height: 32)
    }
}

struct SystemStats: View {
    @ViewState private var previous: [Processor] = []
    @ViewState private var history: [String: [Double]] = [:]
    @ViewState private var ram: [Int64] = []
    @ViewState private var gpuMemory: Int64?
    @ViewState private var averages = "—"
    private let colors: [Color] = [.orange, .blue, .purple]
    private let total = Int64(ProcessInfo.processInfo.physicalMemory)
    private var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return text("Normal", "Нормальное")
        case .fair: return text("Fair", "Умеренное")
        case .serious: return text("Serious", "Высокое")
        case .critical: return text("Critical", "Критическое")
        @unknown default: return "—"
        }
    }

    private func append(_ key: String, _ value: Double) {
        history[key] = Array(((history[key] ?? []) + [value]).suffix(45))
    }

    private func sample() {
        let now = Snapshot.cpu()
        if now.count == previous.count {
            let groups = Dictionary(grouping: now.indices) { Snapshot.clusters[$0] ?? "CPU" }
            for (key, indices) in groups {
                var used = 0.0, all = 0.0
                for i in indices where now[i].total >= previous[i].total && now[i].active >= previous[i].active {
                    used += Double(now[i].active - previous[i].active)
                    all += Double(now[i].total - previous[i].total)
                }
                if all > 0 { append(key, used * 100 / all) }
            }
        }
        previous = now
        let (load, bytes) = Snapshot.gpu()
        if let load { append("GPU", load) }
        gpuMemory = bytes
        ram = memorySnapshot()
        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 {
            averages = loads.map { String(format: "%.2f", $0) }.joined(separator: " · ")
        }
    }

    private func gauge(_ label: String, _ number: Double?, _ color: Color) -> some View {
        VStack(spacing: 4) {
            StatRow(label, value: number.map { String(format: "%.0f%%", $0) } ?? "—")
            ProgressView(value: min(100, max(0, number ?? 0)), total: 100).tint(color)
        }
    }

    var body: some View {
        let keys = Array(history.keys.filter { $0 != "GPU" }.sorted().prefix(3))
        let names = ["M": "Performance", "P": Snapshot.clusters.values.contains("M") ? "Super" : "Performance",
                     "E": "Efficiency", "S": "Super"]
        VStack(spacing: 9) {
            Text("CPU").font(.caption.bold()).foregroundStyle(.secondary)
            if keys.isEmpty { gauge("CPU", nil, .orange) }
            ForEach(keys.indices, id: \.self) { i in
                gauge(names[keys[i]] ?? keys[i], history[keys[i]]?.last, colors[i])
            }
            Trace(values: keys.compactMap { history[$0] }, colors: colors)
            StatRow(text("Thermal state", "Термосостояние"), value: thermal)
            StatRow(text("Load average", "Нагрузка"), value: averages)
            let minutes = Int(ProcessInfo.processInfo.systemUptime / 60)
            StatRow(text("Uptime", "Время работы"), value: "\(minutes / 60)" + text(" h ", " ч ") + "\(minutes % 60)" + text(" min", " мин"))
            Divider()
            gauge("GPU", history["GPU"]?.last, .green)
            StatRow(text("GPU memory", "Память GPU"), value: gpuMemory.map(memory) ?? "—")
            Trace(values: [history["GPU"] ?? []], colors: [.green])
            Divider()
            if ram.count == 4 {
                let labels = [text("Wired", "Закреплённая"), text("Active", "Активная"),
                              text("Compressed", "Сжатая"), text("Available to ZUN", "Доступно ZUN")]
                let palette: [Color] = [.blue, .red, .purple, .secondary]
                StatRow(text("Memory", "Память"), value: memory(total)).bold()
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        ForEach(0..<3, id: \.self) { i in
                            palette[i].frame(width: geo.size.width * Double(ram[i]) / Double(total))
                        }
                        Spacer(minLength: 0)
                    }.background(.quaternary).clipShape(Capsule())
                }.frame(height: 7)
                ForEach(0..<4, id: \.self) { i in
                    HStack {
                        Circle().fill(palette[i]).frame(width: 8, height: 8)
                        Text(labels[i])
                        Spacer()
                        Text(memory(ram[i]))
                    }
                }
            }
        }.font(.callout).monospacedDigit()
        .task {
            sample()
            do {
                try await Task.sleep(for: .milliseconds(350))
                while !Task.isCancelled {
                    sample()
                    try await Task.sleep(for: .seconds(2))
                }
            } catch { }
        }
    }
}

struct MonitorPoint {
    let cpu, gpu, available, temperature: Double?

    init(cpu: Double?, gpu: Double?, available: Int64?, temperature: Double?) {
        self.cpu = cpu.flatMap { (0...100).contains($0) ? $0 : nil }
        self.gpu = gpu.flatMap { (0...100).contains($0) ? $0 : nil }
        self.available = available.flatMap { $0 >= 0 ? Double($0) / Double(gib) : nil }
        self.temperature = temperature.flatMap { $0 > 0 && $0 < 125 ? $0 : nil }
    }
}

private struct MonitorGraph: View {
    let title: String
    let value: String
    let samples: [Double?]
    let ceiling: Double
    private var color: Color { .primary.opacity(0.78) }

    private func draw(_ context: inout GraphicsContext, _ size: CGSize) {
        var previous: CGPoint?
        for (i, sample) in samples.enumerated() {
            guard let sample else { previous = nil; continue }
            let x = CGFloat(45 - samples.count + i) / 44
            let y = 1 - CGFloat(min(1, max(0, sample / ceiling)))
            let point = CGPoint(x: 2 + (size.width - 4) * x, y: 2 + (size.height - 4) * y)
            if let previous {
                var line = Path()
                line.move(to: previous)
                line.addLine(to: point)
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
            if previous == nil || i == samples.count - 1 || samples[i + 1] == nil {
                let dot = CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)
                context.fill(Path(ellipseIn: dot), with: .color(color))
            }
            previous = point
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.chat(12)).foregroundStyle(.secondary)
            Text(value).font(.chat(21, weight: .medium)).monospacedDigit()
            Canvas { context, size in draw(&context, size) }
                .frame(height: 32).accessibilityHidden(true)
        }.tile().accessibilityElement(children: .combine)
    }
}

struct LiveMonitor: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject var runtime: Runtime
    #if ZUN_WORKSPACE_TEST
    let fixture: [MonitorPoint]?
    #endif
    @ViewState private var points: [MonitorPoint] = []
    @ViewState private var workspace: WorkspaceMenu.Snapshot?
    @ViewState private var received: ContinuousClock.Instant?
    @ViewState private var details = false
    @ViewState private var thermal = ProcessInfo.ThermalState.nominal

    private var state: String {
        if catalog.optimized {
            guard let workspace, let received, received.duration(to: .now) < .seconds(5) else { return text("No connection", "Нет связи") }
            if workspace.busy { return text("Busy", "Занята") }
            return workspace.ready ? text("Ready", "Готова") : text("Not loaded", "Не загружена")
        }
        return runtime.asking ? text("Busy", "Занята") : runtime.label
    }

    private var model: String {
        if catalog.optimized { return "Qwen4 35B · A3B" }
        if catalog.serverMode { return catalog.serverTitle }
        return runtime.status.model ?? catalog.selection ?? text("No model selected", "Модель не выбрана")
    }

    private var heat: String {
        switch thermal {
        case .nominal: text("Normal", "Нормальное")
        case .fair: text("Fair", "Умеренное")
        case .serious: text("Serious", "Высокое")
        case .critical: text("Critical", "Критическое")
        @unknown default: "—"
        }
    }

    private func graph(_ title: String, _ key: KeyPath<MonitorPoint, Double?>, _ unit: String,
                       _ maxValue: Double) -> some View {
        let value = points.last?[keyPath: key]
        return MonitorGraph(title: title, value: value.map { $0.formatted(.number.precision(.fractionLength(1))) + unit } ?? "—",
                            samples: points.map { $0[keyPath: key] }, ceiling: maxValue)
    }

    private var speed: some View {
        let replies = Array(runtime.messages.reversed().lazy.filter { $0.role == "assistant" }.prefix(45)).reversed()
        let rates = replies.map { message -> Double? in
            guard let rate = message.info?.rate, rate.isFinite, rate > 0 else { return nil }
            return rate
        }
        let value = (rates.last ?? nil).flatMap { replies.last?.info?.rateText($0) }
        return MonitorGraph(title: text("Current chat · speed per reply", "Текущий чат · скорость по ответам"),
                            value: value ?? "—", samples: rates, ceiling: max(1, rates.compactMap { $0 }.max() ?? 1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(text("View", "Вид"), selection: $details) {
                Text(text("Live", "Сейчас")).tag(false)
                Text(text("System details", "Подробно о Mac")).tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
            if details {
                SystemStats().tile()
            } else {
                VStack(spacing: 10) {
                    StatRow(model, value: state).font(.headline)
                    StatRow(text("Thermal state", "Термосостояние"), value: heat)
                        .foregroundStyle(thermal == .critical ? Color.red : thermal == .serious ? .orange : .secondary)
                }.tile()
                HStack {
                    graph("CPU", \.cpu, "%", 100)
                    graph("GPU", \.gpu, "%", 100)
                }
                HStack {
                    graph(text("Available to ZUN", "Доступно ZUN"), \.available, text(" GiB", " ГиБ"),
                          Double(ProcessInfo.processInfo.physicalMemory) / Double(gib))
                    graph(text("GPU temperature", "Температура GPU"), \.temperature, " °C", 125)
                }
                speed
                Text(text("Up to 45 Mac readings, about 2 seconds apart. Speed is shown for completed replies. ≈ estimated · — unavailable.",
                          "До 45 замеров Mac с интервалом около 2 с. Скорость — по завершённым ответам. ≈ оценка · — нет данных."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.task(id: catalog.optimized && !details) {
            workspace = nil
            received = nil
            guard catalog.optimized && !details else { return }
            while !Task.isCancelled {
                let live = try? await WorkspaceChat.shared.snapshot()
                guard !Task.isCancelled else { return }
                workspace = live
                received = .now
                try? await Task.sleep(for: .seconds(2))
            }
        }.task(id: details) {
            guard !details else { return }
            #if ZUN_WORKSPACE_TEST
            if let fixture { points = fixture; return }
            #endif
            points = []
            var previous: [Processor] = []
            while !Task.isCancelled {
                let now = Processor.sample()
                let cpu = Processor.utilization(from: previous, to: now).map { $0 * 100 }
                previous = now
                let temp: Double?
                if catalog.optimized {
                    temp = (received?.duration(to: .now) ?? .seconds(5)) < .seconds(5) ? workspace?.gpu : nil
                } else {
                    temp = await runtime.monitoredGPU()
                }
                guard !Task.isCancelled else { return }
                thermal = ProcessInfo.processInfo.thermalState
                points.append(MonitorPoint(cpu: cpu, gpu: Snapshot.gpu().0, available: estimatedFreeRAM(), temperature: temp))
                if points.count > 45 { points.removeFirst() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
