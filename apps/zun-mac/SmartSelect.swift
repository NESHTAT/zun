import Foundation
import IOKit
import IOKit.ps

struct SmartSelect {
    enum Goal: String, CaseIterable {
        case chat, code, documents, reasoning, creative
        var title: String {
            switch self {
            case .chat: return text("Chat", "Общение")
            case .code: return text("Programming", "Программирование")
            case .documents: return text("Documents", "Документы")
            case .reasoning: return text("Reasoning", "Рассуждения")
            case .creative: return text("Creative writing", "Творчество")
            }
        }
    }

    enum Mode: String, CaseIterable {
        case auto, eco, balance, performance
        static var selected: Self {
            get { Self(rawValue: UserDefaults.standard.string(forKey: "studioMode") ?? "") ?? .auto }
            set { UserDefaults.standard.set(newValue.rawValue, forKey: "studioMode") }
        }
        var wireName: String {
            switch self {
            case .auto: "auto"
            case .eco: "quiet"
            case .balance: "balanced"
            case .performance: "max"
            }
        }
        var compactTitle: String {
            switch self {
            case .eco: text("Quiet", "Тихий")
            case .performance: text("Max", "Макс.")
            default: title
            }
        }
        var title: String {
            switch self {
            case .auto: return text("Auto", "Авто")
            case .eco: return text("Eco", "Экономия")
            case .balance: return text("Balanced", "Баланс")
            case .performance: return text("Performance", "Производительность")
            }
        }
        enum AutoChoice {
            case warm, lowPower, battery, memory, cpu, balanced
            var mode: Mode { self == .balanced ? .balance : .eco }
            var reason: String {
                switch self {
                case .warm: text("Mac is warm", "Mac нагрелся")
                case .lowPower: text("Low Power Mode", "энергосбережение")
                case .battery: text("on battery", "питание от батареи")
                case .memory: text("less than 1 GiB of estimated headroom", "расчётный запас меньше 1 ГиБ")
                case .cpu: text("CPU load at least 75%", "нагрузка CPU от 75%")
                case .balanced: text("no limits triggered", "нет причин снижать нагрузку")
                }
            }
        }

        static func autoChoice(lowPower: Bool, nominal: Bool, onBattery: Bool,
                               marginGiB: Double?, cpu: Double?) -> AutoChoice {
            if !nominal { return .warm }
            if lowPower { return .lowPower }
            if onBattery { return .battery }
            if let marginGiB, marginGiB < 1 { return .memory }
            if let cpu, (0.75...1).contains(cpu) { return .cpu }
            return .balanced
        }

        var resolved: Mode { launchChoice(marginGiB: nil, cpu: nil)?.mode ?? self }

        func launchChoice(marginGiB: Double?, cpu: Double?) -> AutoChoice? {
            guard self == .auto else { return nil }
            let system = ProcessInfo.processInfo
            return Self.autoChoice(lowPower: system.isLowPowerModeEnabled, nominal: system.thermalState == .nominal,
                                   onBattery: Self.onBattery, marginGiB: marginGiB, cpu: cpu)
        }
        private static var onBattery: Bool {
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
            return (source as String) == kIOPSBatteryPowerValue
        }
    }
    struct Option: Identifiable {
        let title, purpose: String
        let variant: GGUFVariant
        let local: LocalMatch
        let available: Int64?
        var required: Int64 { GGUFModel.budget(variant.asset.size) }
        var headroom: Int64? { available.map { $0 - required } }
        let reason: String?
        var fits: Bool { reason == nil }
        var id: String { variant.asset.hash }
    }

    // A name and size are only a hint. Catalog must verify the pinned SHA-256
    // before selecting either a managed file or a manually copied one.
    enum LocalMatch: Equatable {
        case absent, conflict, candidate(String)

        var fileID: String? {
            if case .candidate(let id) = self { return id }
            return nil
        }
    }

    static func localMatch(_ variant: GGUFVariant, in files: [GGUFModel]) -> LocalMatch {
        let managed = files.filter { $0.file.deletingLastPathComponent().lastPathComponent == variant.folder }
        let matches = managed.isEmpty ? files.filter {
            $0.file.lastPathComponent.caseInsensitiveCompare(variant.asset.name) == .orderedSame
        } : managed
        guard !matches.isEmpty else { return .absent }
        guard matches.count == 1, matches[0].size == variant.asset.size else { return .conflict }
        return .candidate(matches[0].id)
    }

    // A verified local candidate needs neither a staging path nor a partial.
    // Recheck at selection time: the directory may change after ranking.
    static func downloadMatch(_ variant: GGUFVariant, root: URL?, installed: [GGUFModel])
        -> (local: LocalMatch, saved: Int64) {
        let local = localMatch(variant, in: installed)
        guard local == .absent, let root else { return (local, 0) }
        var info = stat()
        guard lstat(root.appendingPathComponent(variant.folder).path, &info) != 0, errno == ENOENT,
              let saved = try? WeightTransfer.saved(WeightTransfer.path(root, variant.asset), size: variant.asset.size)
        else { return (.conflict, 0) }
        return (.absent, saved)
    }

    let chip: String
    let ram: Int64
    let available, disk: Int64?
    let gpuCores: Int?
    let options: [Option]

    // Pinned upstream GGUF files. Never resolve a moving branch at first launch.
    static let candidates: [GGUFVariant] = [
        file("0.6", "Q8_0", 639446688, "23749fefcc72300e3a2ad315e1317431b06b590a",
             "9465e63a22add5354d9bb4b99e90117043c7124007664907259bd16d043bb031"),
        file("1.7", "Q8_0", 1834426016, "90862c4b9d2787eaed51d12237eafdfe7c5f6077",
             "061b54daade076b5d3362dac252678d17da8c68f07560be70818cace6590cb1a"),
        file("4", "Q4_K_M", 2497280256, "bc640142c66e1fdd12af0bd68f40445458f3869b",
             "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"),
        file("8", "Q4_K_M", 5027783488, "7c41481f57cb95916b40956ab2f0b139b296d974",
             "d98cdcbd03e17ce47681435b5150e34c1417f50b5c0019dd560e4882c5745785"),
        file("14", "Q4_K_M", 9001752960, "530227a7d994db8eca5ab5ced2fb692b614357fd",
             "500a8806e85ee9c83f3ae08420295592451379b4f8cf2d0f41c15dffeb6b81f0"),
        file("32", "Q4_K_M", 19762149024, "938a7432affaec9157f883a87164e2646ae17555",
             "efd971561896866f0e910cce52761ca77b1b138090c7f15fe284676d57d1f689")
    ]

    private static func file(_ scale: String, _ quant: String, _ size: Int64,
                             _ revision: String, _ hash: String) -> GGUFVariant {
        let model = "Qwen3-\(scale)B"
        let name = "\(model)-\(quant).gguf"
        return GGUFVariant(repo: "Qwen/\(model)-GGUF", revision: revision, path: name,
                           asset: .init(name: name, size: size, hash: hash))
    }

    static func snapshot(root: URL?, installed: [GGUFModel] = [], keeping id: String? = nil,
                         goal: Goal = .chat, mode: Mode = .balance) -> Self {
        var name = [CChar](repeating: 0, count: 128)
        var size = name.count
        let chip = sysctlbyname("machdep.cpu.brand_string", &name, &size, nil, 0) == 0
            ? String(cString: name) : "Mac"
        let node = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        var cores: Int?
        if node != 0 {
            defer { IOObjectRelease(node) }
            let value = IORegistryEntryCreateCFProperty(node, "gpu-core-count" as CFString, nil, 0)
            if let count = (value?.takeRetainedValue() as? NSNumber)?.intValue, count > 0 { cores = count }
        }
        var volume = root
        while let url = volume, !FileManager.default.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path else { volume = nil; break }
            volume = parent
        }
        let free = try? volume?.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        let disk = free.map { Int64($0) }
        let ram = Int64(ProcessInfo.processInfo.physicalMemory)
        let available = estimatedFreeRAM()
        return Self(chip: chip, ram: ram, available: available, disk: disk, gpuCores: cores,
                    options: rank(ram: ram, available: available, disk: disk, cores: cores,
                                  root: root, installed: installed, keeping: id, goal: goal, mode: mode))
    }

    static func rank(ram: Int64, available: Int64?, disk: Int64?, cores: Int?, root: URL? = nil,
                     installed: [GGUFModel] = [], keeping id: String? = nil,
                     goal: Goal = .chat, mode: Mode = .balance) -> [Option] {
        let labels = [text("Light chat", "Короткие ответы"), text("Everyday chat", "Повседневный чат"),
                      text("Writing", "Работа с текстом"), text("General purpose", "Универсальная"),
                      text("Code and analysis", "Код и анализ"), text("Complex tasks", "Сложные задачи")]
        let all = candidates.enumerated().map { i, variant -> Option in
            let asset = variant.asset
            let (local, saved) = downloadMatch(variant, root: root, installed: installed)
            let need = GGUFModel.budget(asset.size)
            let reason: String?
            let free = available.map { max(0, min($0, ram)) }
            if free == nil { reason = text("RAM unknown", "Нет оценки памяти") }
            else if let free, need > free {
                reason = text("RAM shortfall: ", "Не хватает RAM: ") + memory(max(need - free, gib / 100))
            } else if local == .conflict {
                reason = text("File conflict. Choose manually.", "Конфликт файлов. Выберите вручную.")
            } else if local.fileID != nil { reason = nil }
            else if disk == nil { reason = text("Disk space unknown", "Нет оценки места") }
            else if (disk ?? 0) <= asset.size - saved + 2 * gib {
                reason = text("Not enough disk space", "Недостаточно места")
            } else { reason = nil }
            return Option(title: String(variant.path.dropLast(5)), purpose: labels[i], variant: variant,
                          local: local, available: free, reason: reason)
        }
        // Prefer breathing room over the largest model that barely fits.
        // Missing IORegistry data is not evidence of a high-end GPU.
        let gpu = cores ?? 0
        let base = gpu < 12 ? 2 : gpu < 24 ? 3 : gpu < 40 ? 4 : 5
        let target: Int
        switch goal {
        case .chat: target = base
        case .documents: target = min(3, base - 1)
        case .creative: target = min(4, base + 1)
        case .code: target = min(5, base + 1)
        case .reasoning: target = min(5, base + 2)
        }
        let effective = mode.resolved
        let limit = effective == .eco ? min(2, target - 1) : target + (effective == .performance ? 1 : 0)
        let preferred = all.indices.last { i in
            i <= limit && all[i].fits && GGUFModel.budget(all[i].variant.asset.size) + gib <= min(ram, available ?? 0)
        } ?? all.firstIndex(where: \.fits) ?? 0
        let fitting = all.indices.filter { all[$0].fits }
        // Prefer a nearby local model, never a heavier model or a much smaller
        // model just to avoid a download. Keep the original suggestion available.
        let local = fitting.last { $0 <= preferred && all[$0].local.fileID != nil }
        let best = local.flatMap { preferred - $0 <= 1 ? $0 : nil } ?? preferred
        let lighter = fitting.last(where: { $0 < best }) ?? best
        let priority = [best, preferred, local ?? lighter, lighter, fitting.last ?? best]
        var seen = Set<Int>()
        let indices = (priority + Array(fitting.reversed()) + Array(all.indices)).filter { seen.insert($0).inserted }
        var choices = indices.prefix(3).map { all[$0] }
        // A live RAM change must not silently discard the model the user clicked.
        if let id, !choices.contains(where: { $0.id == id }), let selected = all.first(where: { $0.id == id }) {
            choices[choices.count - 1] = selected
        }
        return choices
    }
}
