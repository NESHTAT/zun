import Foundation
import MachO.dyld.utils

// Inspect the libraries used by mlx_worker.py without importing MLX or loading weights.
enum MLXCompatibility {
    static let python = URL(fileURLWithPath: "/Applications/oMLX.app/Contents/Resources/Python")
    static let package = python.appendingPathComponent("framework-mlx-base/lib/python3.11/site-packages/mlx")

    static func validate(package: URL = package,
                         system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws {
        let core = ["core.cpython-311-darwin.so", "core.abi3.so", "core.so"]
            .map { package.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        let invalid = ModelCLI.Failure(error: text("Cannot verify the installed MLX libraries. Check oMLX.",
                                                   "Не удалось проверить библиотеки MLX. Проверьте установку oMLX."))
        guard let core else { throw invalid }
        var files = [core, package.appendingPathComponent("lib/libmlx.dylib")]
        let jaccl = package.appendingPathComponent("lib/libjaccl.dylib")
        if FileManager.default.fileExists(atPath: jaccl.path) { files.append(jaccl) }
        var minimum: UInt32 = 0
        for file in files {
            var version: UInt32?
            let result = macho_best_slice(file.path) { header, _, size in
                guard header.pointee.magic == MH_MAGIC_64, header.pointee.cputype == CPU_TYPE_ARM64 else { return }
                let offset = MemoryLayout<mach_header_64>.size
                let length = Int(header.pointee.sizeofcmds)
                guard length <= size - offset else { return }
                let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(header).advanced(by: offset), count: length)
                version = minimumVersion(bytes, count: header.pointee.ncmds)
            }
            guard result == 0, let version else { throw invalid }
            minimum = max(minimum, version)
        }
        try require(minimum, system: system)
    }

    static func minimumVersion(_ bytes: UnsafeRawBufferPointer, count: UInt32) -> UInt32? {
        var offset = 0
        for _ in 0..<count {
            guard bytes.count - offset >= MemoryLayout<load_command>.size else { return nil }
            let command = bytes.loadUnaligned(fromByteOffset: offset, as: load_command.self)
            let length = Int(command.cmdsize)
            guard length >= MemoryLayout<load_command>.size, length <= bytes.count - offset else { return nil }
            if command.cmd == LC_BUILD_VERSION {
                guard length >= MemoryLayout<build_version_command>.size else { return nil }
                let build = bytes.loadUnaligned(fromByteOffset: offset, as: build_version_command.self)
                return build.platform == PLATFORM_MACOS && build.minos != 0 ? build.minos : nil
            }
            offset += length
        }
        return nil
    }

    static func require(_ minimum: UInt32, system: OperatingSystemVersion) throws {
        let major = Int(minimum >> 16), minor = Int(minimum >> 8 & 255), patch = Int(minimum & 255)
        guard (system.majorVersion, system.minorVersion, system.patchVersion) < (major, minor, patch) else { return }
        let version = "\(major).\(minor)" + (patch == 0 ? "" : ".\(patch)")
        throw ModelCLI.Failure(error: text("The installed MLX libraries require macOS \(version) or later.",
                                           "Установленные библиотеки MLX требуют macOS \(version) или новее."))
    }
}
