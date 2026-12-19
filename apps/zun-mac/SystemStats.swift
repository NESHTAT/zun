import SwiftUI
import IOKit
import Darwin

private func property(_ node: io_object_t, _ name: String) -> Any? {
    IORegistryEntryCreateCFProperty(node, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private struct Processor {
    let active: UInt64
    let total: UInt64
}

func estimatedFreeRAM() -> Int64? {
    let counts = Snapshot.ram()
    guard counts.count == 4 else { return nil }
    return max(0, Int64(ProcessInfo.processInfo.physicalMemory) - counts.prefix(3).reduce(0, +))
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

    static func ram() -> [Int64] {
        var stats = vm_statistics64_data_t()
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var length = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let code = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(length)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &length)
            }
        }
        guard code == KERN_SUCCESS else { return [] }
        return [stats.wire_count, stats.active_count, stats.compressor_page_count, stats.free_count]
            .map { Int64($0) * Int64(vm_kernel_page_size) }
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
        ram = Snapshot.ram()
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
                              text("Compressed", "Сжатая"), text("Free pages", "Свободные страницы")]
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
