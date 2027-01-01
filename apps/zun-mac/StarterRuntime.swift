import Foundation
import CryptoKit

// Only this exact upstream build can be unpacked. Never run downloaded tools
// during installation, replace an existing runtime, or change Gatekeeper.
enum StarterRuntime {
    static let archive = InklingSource.Asset(name: "llama-b13521-bin-macos-arm64.tar.gz", size: 17_858_849,
        hash: "a39493159cef2d01ed895a337104afaa774d7f57fc2d93097a0f0469fa2aa506")
    static let server = InklingSource.Asset(name: "llama-server", size: 49_984,
        hash: "b98ac18a32c1f421253cdf26b304884469a9f40f585d1bab8579544ca3a3108f")
    static var parent: URL {
        #if ZUN_WORKSPACE_TEST
        if let folder = ProcessInfo.processInfo.environment["ZUN_TEST_RUNTIME"] {
            return URL(fileURLWithPath: folder, isDirectory: true)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ZUN Studio/Runtime")
    }

    static func trusted(_ request: URLRequest) -> Bool {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return ["github.com", "release-assets.githubusercontent.com"].contains(url.host ?? "")
    }

    // Digest of the sorted upstream library names and either the raw content
    // digest or the literal symlink target. Do not follow unverified links.
    static func verify(_ directory: URL) throws {
        let fs = FileManager.default
        let executable = directory.appendingPathComponent(server.name)
        guard try executable.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              fs.isExecutableFile(atPath: executable.path) else { throw InklingSource.Failure.integrity }
        try server.verify(executable)
        var digest = SHA256()
        let names = try fs.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".dylib") }.sorted()
        guard names.count == 35 else { throw InklingSource.Failure.integrity }
        for name in names {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(name)
            let info = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            digest.update(data: Data((name + "\n").utf8))
            if info.isSymbolicLink == true {
                let target = try fs.destinationOfSymbolicLink(atPath: file.path)
                digest.update(data: Data(("link:" + target + "\n").utf8))
            } else {
                guard info.isRegularFile == true, let size = info.fileSize, size < 16 << 20 else {
                    throw InklingSource.Failure.integrity
                }
                digest.update(data: Data(SHA256.hash(data: try Data(contentsOf: file))))
            }
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() ==
            "d89b3c073a740246e31a8e586e8dbdc73fcb3ad6361902dc5daa027194eb592f"
        else { throw InklingSource.Failure.integrity }
    }

    static var location: URL {
        parent.appendingPathComponent("llama-b13521").appendingPathComponent(server.name)
    }

    @discardableResult
    static func prepare() async throws -> URL {
        do { return try await resolve(in: parent, resources: Bundle.main.resourceURL) }
        catch is CancellationError { throw CancellationError() }
        catch {
            throw ModelCLI.Failure(error: text(
                "Couldn’t prepare the model. Check free disk space and try again.",
                "Не удалось подготовить модель. Проверьте свободное место на диске и повторите попытку."))
        }
    }

    static func resolve(in root: URL, resources: URL?) async throws -> URL {
        try Task.checkCancellation()
        // Keep an incomplete or modified installation intact. Use a separate,
        // verified copy instead of asking the user to repair it.
        var directory = root
        for candidate in [root, root.appendingPathComponent("Managed-\(archive.hash.prefix(12))")] {
            let folder = candidate.appendingPathComponent("llama-b13521")
            directory = candidate
            if !FileManager.default.fileExists(atPath: folder.path) { break }
            if (try? verify(folder)) != nil { return folder.appendingPathComponent(server.name) }
            try Task.checkCancellation()
        }
        let binary = directory.appendingPathComponent("llama-b13521").appendingPathComponent(server.name)
        if let file = resources?.appendingPathComponent(archive.name),
           FileManager.default.fileExists(atPath: file.path) {
            try await install(file, in: directory)
            return binary
        }
        #if ZUN_WORKSPACE_TEST
        if ProcessInfo.processInfo.environment["ZUN_TEST_RUNTIME"] != nil {
            throw InklingSource.Failure.integrity
        }
        #endif
        // Unpackaged developer builds can still fetch the pinned archive.
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://github.com/ggml-org/llama.cpp/releases/download/b13521/")!
            .appendingPathComponent(archive.name)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { completion.resume(throwing: CancellationError()); return }
                task.delegate = InklingSource.Transfer(archive.size, destination: file, completion: completion,
                                                       runtimeArchive: true) { _ in }
                task.resume()
            }
        } onCancel: { task.cancel() }
        try await install(file, in: directory)
        return binary
    }

    static func install(_ file: URL, in directory: URL, extractionTimeout: Duration = .seconds(60)) async throws {
        try archive.verify(file)
        let fs = FileManager.default
        try fs.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("llama-b13521")
        guard !fs.fileExists(atPath: target.path) else { throw InklingSource.Failure.exists }
        let temp = directory.appendingPathComponent(".setup-\(UUID().uuidString)")
        try fs.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: temp) }
        try Task.checkCancellation()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", file.path, "-C", temp.path, "llama-b13521/llama-server",
                         "llama-b13521/LICENSE", "llama-b13521/*.dylib"]
        tar.environment = ["PATH": "/usr/bin:/bin"]
        tar.standardInput = FileHandle.nullDevice
        // On cancellation the child must exit before the staging directory is removed.
        _ = try await DiagnosticReport.run(tar, limit: 64 * 1024, timeout: extractionTimeout, includeErrors: true)
        let stage = temp.appendingPathComponent("llama-b13521")
        let binary = stage.appendingPathComponent(server.name)
        guard tar.terminationStatus == 0, fs.isExecutableFile(atPath: binary.path),
              fs.isReadableFile(atPath: stage.appendingPathComponent("LICENSE").path)
        else { throw InklingSource.Failure.integrity }
        try verify(stage)
        try Task.checkCancellation()
        try fs.moveItem(at: stage, to: target)
    }
}
