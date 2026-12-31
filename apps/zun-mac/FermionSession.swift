import Foundation
import Metal

// Only an app-packaged helper is eligible. No PATH, external Python or model-folder executables.
@MainActor
final class FermionSession: PipeChat {
    static let version = "0.3.46"
    static let model = "Neutrino-2"

    static var helper: URL? {
        guard #available(macOS 27, *), MTLCreateSystemDefaultDevice() != nil else { return nil }
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let url = bundle.appendingPathComponent("Contents/Helpers/zun-fermion")
        guard bundle.pathExtension == "app", url.resolvingSymlinksInPath().path == url.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    static func checkAdmission() throws {
        // Keep the existing conservative desktop budget until measured on clean Macs.
        guard ProcessInfo.processInfo.physicalMemory >= 32 << 30,
              let free = estimatedFreeRAM(), free >= Mirai.minimumAvailable
        else { throw InferenceGuard.Failure.memory }
        guard [8001, 8002, 8003, 18089].allSatisfy({ GGUFModel.portAvailable(UInt16($0)) })
        else { throw ModelCLI.Failure(error: text("Stop other local engines first.", "Сначала остановите другие локальные движки.")) }
    }

    func configure(_ process: Process, folder: URL, draft: Bool) {
        process.arguments = ["--model-dir", folder.path] + (draft ? ["--draft-v4"] : [])
        process.currentDirectoryURL = Bundle.main.bundleURL
        process.environment = ["FERMION_BACKEND": "metal", "HF_HUB_OFFLINE": "1",
                               "COLLIDER_NO_PREFIX_CACHE": "1", "HF_HUB_DISABLE_TELEMETRY": "1"]
        process.standardError = FileHandle.nullDevice
        attach(process)
    }
}
