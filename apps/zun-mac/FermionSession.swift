import Foundation
import Metal

// Only an app-packaged helper is eligible. No PATH, external Python or model-folder executables.
@MainActor
final class FermionSession: PipeChat {
    // fermion_worker.py requires prompt + requested output strictly below max_seq.
    nonisolated static func usableContext(_ context: Int) -> Int { context - 1 }
    override var usableContext: Int { Self.usableContext(context) }

    static let version = "0.3.46"
    static let model = "Neutrino-2"

    // Populate only after redistribution approval and a clean-Mac packaging check.
    // Neither a user preference nor an executable dropped into Helpers is a pin.
    private static let approved: InklingSource.Asset? = nil

    enum Availability: Equatable {
        case unsupported, missing, unverified, available
    }

    static let availability: Availability = {
        guard #available(macOS 27, *), MTLCreateSystemDefaultDevice() != nil,
              ProcessInfo.processInfo.physicalMemory >= 32 << 30 else { return .unsupported }
        guard let helper else { return .missing }
        guard let approved, approved.hash.count == 64,
              (try? helper.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(approved.size)
        else { return .unverified }
        return .available
    }()

    static var launchCandidate: (url: URL, asset: InklingSource.Asset)? {
        guard availability == .available, let helper, let approved else { return nil }
        return (helper, approved)
    }

    private static var helper: URL? {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let url = bundle.appendingPathComponent("Contents/Helpers/zun-fermion")
        guard bundle.pathExtension == "app", url.resolvingSymlinksInPath().path == url.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    // Fermion 0.3.46 profiles.mac_working_set_gb: FP16 live cache, prefix
    // and conversation snapshots. Fixed MiB: KV base, scratch, two snapshot headers.
    enum Window: Int, CaseIterable {
        case compact = 4096, medium = 8192, large = 16384, extended = 32768

        var cacheBytes: Int64 {
            Int64(2 * rawValue + min(rawValue, 28672)) * 32768
        }

        func workingSet(draft: Bool) -> Int64 {
            let weights = NeutrinoBundle.weights.size + (draft ? NeutrinoBundle.accelerator.size : 0)
            return weights + cacheBytes + ((180 + 600 + 2 * 230) << 20)
        }

        static func fit(physical: UInt64, free: Int64?, metal: UInt64, draft: Bool) throws -> Self {
            guard physical >= 32 << 30, let free, free >= Mirai.minimumAvailable,
                  let window = allCases.reversed().first(where: {
                      $0.cacheBytes - compact.cacheBytes <= free - Mirai.minimumAvailable &&
                      UInt64($0.workingSet(draft: draft)) <= metal / 100 * 85
                  }) else { throw InferenceGuard.Failure.memory }
            return window
        }
    }

    static func checkAdmission(draft: Bool) throws -> Window {
        guard let device = MTLCreateSystemDefaultDevice()
        else { throw InferenceGuard.Failure.memory }
        guard [8001, 8002, 8003, 18089].allSatisfy({ GGUFModel.portAvailable(UInt16($0)) })
        else { throw ModelCLI.Failure(error: text("Stop other local engines first.", "Сначала остановите другие локальные движки.")) }
        return try Window.fit(physical: ProcessInfo.processInfo.physicalMemory, free: estimatedFreeRAM(),
                              metal: device.recommendedMaxWorkingSetSize, draft: draft)
    }

    func configure(_ process: Process, folder: URL, draft: Bool) {
        process.arguments = ["--model-dir", folder.path, "--context", String(context)] + (draft ? ["--draft-v4"] : [])
        process.currentDirectoryURL = Bundle.main.bundleURL
        process.environment = ["FERMION_BACKEND": "metal", "HF_HUB_OFFLINE": "1",
                               "COLLIDER_NO_PREFIX_CACHE": "1", "FERMION_CONV_SPILL_GB": "0",
                               "HF_HUB_DISABLE_TELEMETRY": "1"]
        process.standardError = FileHandle.nullDevice
        attach(process)
    }
}
