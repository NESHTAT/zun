import Foundation
import Metal

enum Mirai {
    static let standard = "Qwen4-35B-A3B-M"
    static let names = [standard, "Qwen4-35B-A3B-Mirai-M", "Qwen4-35B-A3B-Uncensored-Mirai-M"]
    static let revision = "4d3b9b022df37ee41034b8bf0f52a42b442197ec"
    static let assets: [InklingSource.Asset] = [
        .init(name: "config.json", size: 168620, hash: "4ee21668f5a4d67b8984348008f78f328a2227cfe56e052dbfb1b35a8d18b880"),
        .init(name: "speculator/config.json", size: 18207, hash: "eedd17e2bcbef91d23f0b06ff740edc9eeb17540e25b376697ad4f847a9212f9"),
        .init(name: "speculator/shapes.json", size: 233, hash: "bfb414769a0d8ec992a12b0fac12544711da31b74f92d528645f4f4ada003055"),
        .init(name: "tokenizer.json", size: 13305274, hash: "acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e"),
        .init(name: "speculator/model.safetensors", size: 115622302, hash: "d3f19b3b6451b06fdd5df69480494610614ec8a53aee52cb15602725f4d60cff"),
        .init(name: "model.safetensors", size: 31406873566, hash: "42035f6c0544fac44b3aebed1407c71d4528b13b0bcc540eac927265b1e7ce37")
    ]
    static let total = assets.reduce(Int64(0)) { $0 + $1.size }
    static var worker: URL? {
        guard #available(macOS 27, *), ProcessInfo.processInfo.physicalMemory >= 32 << 30,
              MTLCreateSystemDefaultDevice() != nil else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/zun-qwen4")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func plan(_ folder: URL) throws -> ServerPlan {
        guard names.contains(folder.lastPathComponent) else { throw InklingSource.Failure.integrity }
        for asset in assets {
            let file = folder.appendingPathComponent(asset.name)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard file.resolvingSymlinksInPath().standardizedFileURL == file.standardizedFileURL,
                  values.isRegularFile == true, values.fileSize == Int(asset.size) else {
                throw InklingSource.Failure.integrity
            }
            if asset.size < 1 << 20 { try asset.verify(file) }
        }
        let encoding = folder.appendingPathComponent("encoding.json")
        guard encoding.resolvingSymlinksInPath().standardizedFileURL == encoding.standardizedFileURL,
              try encoding.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw InklingSource.Failure.integrity
        }
        guard let free = estimatedFreeRAM() else { throw InferenceGuard.Failure.memory }
        let available = Double(free) / Double(gib)
        return ServerPlan(status: available >= 22 ? "PREFLIGHT_OK" : "BLOCKED",
                          model: folder.lastPathComponent, server: nil,
                          memory_estimate: .init(estimated_available_gib: available,
                            scenarios: [.init(context: 131072, budget_gib: 22, margin_gib: available - 22)]),
                          problems: [])
    }

    static func arguments(folder: URL, mode: SmartSelect.Mode) -> [String] {
        let profile: String = switch mode {
        case .auto: "auto"
        case .balance: "balanced"
        case .eco: "quiet"
        case .performance: "max"
        }
        return ["server", "--host", "127.0.0.1", "--port", "8003", "--model", folder.path,
                "--prefix-cache", "--q4-lab", profile, "--desktop-session", "--zun-session-key"]
    }
}
