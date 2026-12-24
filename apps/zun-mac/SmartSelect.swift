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
        var title: String {
            switch self {
            case .auto: return text("Auto", "Авто")
            case .eco: return text("Quiet", "Тихий")
            case .balance: return text("Balanced", "Баланс")
            case .performance: return text("Max", "Макс.")
            }
        }
        var resolved: Mode {
            guard self == .auto else { return self }
            let system = ProcessInfo.processInfo
            return resolve(lowPower: system.isLowPowerModeEnabled, nominal: system.thermalState == .nominal,
                           onBattery: Self.onBattery)
        }
        func resolve(lowPower: Bool, nominal: Bool, onBattery: Bool) -> Mode {
            guard self == .auto else { return self }
            return lowPower || !nominal || onBattery ? .eco : .balance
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
        let reason: String?
        let recovery: String?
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
        let labels = [text("Simple prompts · check facts", "Простые вопросы · проверяйте факты"), text("Everyday chat", "Повседневный чат"),
                      text("Writing", "Работа с текстом"), text("General purpose", "Универсальная"),
                      text("Code and analysis", "Код и анализ"), text("Complex tasks", "Сложные задачи")]
        let all = candidates.enumerated().map { i, variant -> Option in
            let asset = variant.asset
            let local = localMatch(variant, in: installed)
            let saved = root.flatMap { try? WeightTransfer.saved(WeightTransfer.path($0, asset), size: asset.size) } ?? 0
            let need = GGUFModel.budget(asset.size)
            let reason: String?
            let recovery: String?
            if available == nil {
                reason = text("Couldn’t check free memory", "Не удалось проверить память")
                recovery = text("Try checking again in a moment.", "Повторите проверку через несколько секунд.")
            }
            else if need > min(available ?? 0, ram) {
                reason = text("Available RAM required: ", "Нужно свободной памяти: ") + memory(need)
                recovery = need > ram
                    ? text("This model needs more memory than this Mac has.", "Этой модели нужно больше памяти, чем есть на Mac.")
                    : text("Available now: ", "Сейчас свободно: ") + memory(available ?? 0) +
                      text(". Close unused apps and check again.", ". Закройте ненужные приложения и повторите проверку.")
            } else if local == .conflict {
                reason = text("File conflict. Choose manually.", "Конфликт файлов. Выберите вручную.")
                recovery = text("Open the library and check the existing file.", "Откройте библиотеку и проверьте файл модели.")
            } else if local.fileID != nil { reason = nil; recovery = nil }
            else if disk == nil {
                reason = text("Couldn’t check disk space", "Не удалось проверить место на диске")
                recovery = text("Check access to the models folder.", "Проверьте доступ к папке моделей.")
            }
            else if (disk ?? 0) <= asset.size - saved + 2 * gib {
                reason = text("Not enough disk space", "Не хватает места на диске")
                recovery = text("Free up disk space or choose another folder. Space needed: ",
                                "Освободите место или выберите другую папку. Нужно свободного места: ") + memory(asset.size - saved + 2 * gib)
            } else { reason = nil; recovery = nil }
            return Option(title: String(variant.path.dropLast(5)), purpose: labels[i], variant: variant,
                          local: local, reason: reason, recovery: recovery)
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
        // Quiet paces the engine, but need not drop below 4B on a capable Mac.
        let limit = effective == .eco ? 2 : max(2, target + (effective == .performance ? 1 : 0))
        let fitting = all.indices.filter { all[$0].fits }
        let preferred = fitting.last { i in
            i <= limit && GGUFModel.budget(all[i].variant.asset.size) + gib <= min(ram, available ?? 0)
        } ?? fitting.last(where: { $0 <= limit }) ?? fitting.first ?? 0
        // Prefer a nearby local model, never a heavier model or a much smaller
        // model just to avoid a download. Keep the original suggestion available.
        let local = fitting.last { $0 <= preferred && all[$0].local.fileID != nil }
        let best = local.flatMap { $0 >= 2 && preferred - $0 <= 1 ? $0 : nil } ?? preferred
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
