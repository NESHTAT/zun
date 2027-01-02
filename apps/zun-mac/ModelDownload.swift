import Foundation
import CryptoKit
import Darwin

// Detect replacement or edits between inspection and launch without rereading weights.
struct ModelFileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let changedSeconds, changedNanos, modifiedSeconds, modifiedNanos: Int

    init(_ url: URL) throws {
        var info = stat()
        guard url.resolvingSymlinksInPath().path == url.path,
              lstat(url.path, &info) == 0 else { throw InklingSource.Failure.integrity }
        try self.init(info)
    }

    init(descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw InklingSource.Failure.integrity }
        try self.init(info)
    }

    init(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG else { throw InklingSource.Failure.integrity }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
    }
}

// Only data files from a fixed revision. No repository scripts or remote templates.
enum InklingSource {
    // Cancellation stops URLSession immediately; only an explicit pause keeps data.
    final class Pause: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func request() { lock.withLock { value = true } }
        var requested: Bool { lock.withLock { value } }
    }

    static let folder = "Inkling-2-Mini-M"
    static let revision = "24a59330a7ca7a67bd88d061a6f1e48f4209c387"
    struct Asset {
        let name: String
        let size: Int64
        let hash: String
        private var isWeight: Bool {
            name.hasSuffix(".safetensors") || name.lowercased().hasSuffix(".gguf") || name.hasSuffix(".weights")
        }
        var resumable: Bool {
            hash.count == 64 && hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) &&
                isWeight
        }

        func verify(_ url: URL) throws {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            try verify(file)
        }

        func verify(_ file: FileHandle) throws {
            guard try file.seekToEnd() == UInt64(size) else { throw Failure.integrity }
            try file.seek(toOffset: 0)
            // A one-pass checksum should not fill the file cache just before launch.
            if size >= 1 << 30 { _ = fcntl(file.fileDescriptor, F_NOCACHE, 1) }
            // Hub uses Git blob IDs for small non-LFS metadata, never for weights.
            if hash.count == 40 {
                guard size <= 64 << 20, !isWeight
                else { throw Failure.integrity }
                var git = Insecure.SHA1()
                git.update(data: Data("blob \(size)\0".utf8))
                while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
                    try Task.checkCancellation()
                    git.update(data: data)
                }
                guard git.finalize().map({ String(format: "%02x", $0) }).joined() == hash
                else { throw Failure.integrity }
                return
            }
            var digest = SHA256()
            while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
                try Task.checkCancellation()
                digest.update(data: data)
            }
            guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == hash
            else { throw Failure.integrity }
        }
    }
    static let assets = [
        Asset(name: "LICENSE", size: 11358, hash: "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
        Asset(name: "config.json", size: 155702, hash: "1f11fdecbc4c2e5f19c0b75a962b1dd324c865ffe85ed51ca76cb13a1df98749"),
        Asset(name: "tokenizer.json", size: 26178679, hash: "c1706446496c8717a6e503ff4a5665dd86e31daa90ac042bd20935eeae023b0f"),
        Asset(name: "model.safetensors", size: 14966223860, hash: "b23ed6ff4ad6c7eddeed31c9eabe84ba07989236e357801403f0a266b4599442")
    ]
    static let total = assets.reduce(Int64(0)) { $0 + $1.size }
    enum Failure: LocalizedError {
        case integrity, space, exists, server
        var errorDescription: String? {
            switch self {
            case .integrity: return text("File verification failed. Check the source before retrying.", "Файл не прошёл проверку. Сверьте источник перед повторной загрузкой.")
            case .space: return text("Free space for the download plus 2 GiB and try again.", "Освободите место для загрузки плюс 2 ГиБ и повторите.")
            case .exists: return text("Folder already exists. Refresh the library or choose another folder.", "Папка уже существует. Обновите библиотеку или выберите другую папку.")
            case .server: return text("Download failed. Check your connection and try again.", "Не удалось скачать файл. Проверьте соединение и повторите.")
            }
        }
    }

    static func trusted(_ request: URLRequest) -> Bool {
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
    }

    // URLSession serializes callbacks for this single file on its delegate queue.
    final class Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let expected: Int64
        let report: @Sendable (Int64) -> Void
        let destination: URL
        let runtimeArchive: Bool
        let completion: CheckedContinuation<Void, Error>
        private var result: Result<Void, Error>?
        init(_ size: Int64, destination: URL, completion: CheckedContinuation<Void, Error>,
             runtimeArchive: Bool = false, report: @escaping @Sendable (Int64) -> Void) {
            self.runtimeArchive = runtimeArchive
            expected = size
            self.destination = destination
            self.completion = completion
            self.report = report
        }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            let trusted = runtimeArchive ? StarterRuntime.trusted(request) : InklingSource.trusted(request)
            completionHandler(trusted ? request : nil)
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            result = Result {
                guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.server }
                try FileManager.default.moveItem(at: location, to: destination)
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error { completion.resume(throwing: error) }
            else { completion.resume(with: result ?? .failure(Failure.server)) }
        }
        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytes: Int64,
                        totalBytesWritten written: Int64, totalBytesExpectedToWrite length: Int64) {
            if written > expected || length > expected { downloadTask.cancel(); return }
            if written == expected || written >> 23 != (written - bytes) >> 23 { report(written) }
        }
    }

    static func checkSpace(free: Int64, remaining: Int64) throws {
        guard remaining >= 0, free > remaining, free - remaining > 2 << 30 else { throw Failure.space }
    }

    struct DownloadBudget {
        let total: Int64
        let saved: Int64

        init(assets: [Asset], saved: Int64, free: Int64) throws {
            // Use the selected manifest for both disk admission and progress.
            total = assets.reduce(Int64(0)) { $0 + $1.size }
            guard total > 0, saved >= 0, saved <= total else { throw Failure.integrity }
            try checkSpace(free: free, remaining: total - saved)
            self.saved = saved
        }

        func progress(_ bytes: Int64) -> Double { Double(bytes) / Double(total) }
    }

    // A dangling symlink occupies the name even though fileExists follows it.
    static func targetAvailable(_ target: URL) -> Bool {
        var info = stat()
        return lstat(target.path, &info) != 0 && errno == ENOENT
    }

    static func install(at root: URL, variant: GGUFVariant? = nil, bundle: MLXBundle? = nil, mirai: Bool = false, pause: Pause,
                        progress: @escaping @Sendable (Double) -> Void) async throws {
        guard variant == nil || bundle == nil else { throw Failure.integrity }
        guard !mirai || (variant == nil && bundle == nil) else { throw Failure.integrity }
        let folder = mirai ? Mirai.standard : (bundle?.folder ?? variant?.folder ?? Self.folder)
        let assets = mirai ? Mirai.assets : (bundle?.assets ?? variant.map { [$0.asset] } ?? Self.assets)
        let fs = FileManager.default
        try fs.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appendingPathComponent(folder)
        guard targetAvailable(target) else { throw Failure.exists }
        let weights = assets.filter(\.resumable)
        let partials = weights.map { WeightTransfer.path(root, $0) }
        guard Set(partials).count == weights.count else { throw Failure.integrity }
        var saved: [URL: ModelFileStamp] = [:]
        for (asset, partial) in zip(weights, partials) {
            saved[partial] = try WeightTransfer.snapshot(partial, size: asset.size)
        }
        let free = try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        let budget = try DownloadBudget(assets: assets, saved: saved.values.reduce(0) { $0 + $1.size }, free: Int64(free))
        let stagingRoot = root.appendingPathComponent(".zun-\(UUID().uuidString)")
        try fs.createDirectory(at: stagingRoot, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: stagingRoot) }
        let stage = stagingRoot.appendingPathComponent(folder)
        try fs.createDirectory(at: stage, withIntermediateDirectories: false)
        if mirai {
            try fs.createDirectory(at: stage.appendingPathComponent("speculator"), withIntermediateDirectories: false)
        }
        var completed: [(URL, URL)] = []
        var installed = false
        defer {
            if Task.isCancelled && !pause.requested && !installed {
                // Only discard untouched prefixes from this installation's preflight.
                for (asset, partial) in zip(weights, partials) {
                    if let stamp = saved[partial] {
                        try? WeightTransfer.discard(root, asset: asset, expected: stamp)
                    }
                }
            } else if !installed {
                // Preserve verified earlier shards when a later download fails.
                for (file, partial) in completed { try? fs.moveItem(at: file, to: partial) }
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var done = budget.saved
        progress(budget.progress(done))
        var checked = false
        for asset in assets {
            try Task.checkCancellation()
            if let bundle, !checked, asset.name.hasSuffix(".safetensors") {
                try bundle.validateMetadata(stage)
                checked = true
            }
            let base = done
            let repo = bundle?.repo ?? variant?.repo ?? "trymirai/\(folder)"
            let ref = mirai ? Mirai.revision : (bundle?.revision ?? variant?.revision ?? revision)
            let url = URL(string: "https://huggingface.co")!.appendingPathComponent(repo)
                .appendingPathComponent("resolve").appendingPathComponent(ref)
                .appendingPathComponent(variant?.path ?? asset.name)
            let destination = stage.appendingPathComponent(asset.name)
            if asset.resumable {
                let partial = WeightTransfer.path(root, asset)
                let stamp = saved[partial]
                let previous = stamp?.size ?? 0
                try await WeightTransfer.fetch(session: session, url: url, asset: asset, partial: partial,
                                               snapshot: stamp, destination: destination, pause: pause) { bytes in
                    progress(budget.progress(base + bytes - previous))
                }
                completed.append((destination, partial))
                if variant != nil { _ = try GGUFModel.inspect(destination) }
                done += asset.size - previous
                continue
            }
            let retries = (bundle != nil || mirai) && !asset.name.hasSuffix(".safetensors") ? 2 : 0
            for attempt in 0...retries {
                let task = session.downloadTask(with: url)
                do {
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                            guard !Task.isCancelled else { completion.resume(throwing: CancellationError()); return }
                            task.delegate = Transfer(asset.size, destination: destination, completion: completion) { bytes in
                                progress(budget.progress(base + bytes))
                            }
                            task.resume()
                        }
                    } onCancel: { task.cancel() }
                    break
                } catch let error as URLError where attempt < retries && !fs.fileExists(atPath: destination.path)
                    && [.secureConnectionFailed, .timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {
                    try await Task.sleep(for: .milliseconds(500 << attempt))
                }
            }
            try asset.verify(destination)
            if variant != nil { _ = try GGUFModel.inspect(destination) }
            done += asset.size
            progress(budget.progress(done))
        }
        try Task.checkCancellation()
        if bundle != nil {
            let inspection = try await ModelCLI(directory: stagingRoot).inspect(folder)
            guard inspection.weights.shards != nil, inspection.estimate != nil else { throw Failure.integrity }
            try Task.checkCancellation()
        }
        if mirai {
            try Data(#"[{"name":"qwen4","type":"hanashi"}]"#.utf8)
                .write(to: stage.appendingPathComponent("encoding.json"), options: .withoutOverwriting)
        }
        try Task.checkCancellation()
        // The target may have appeared while downloading. Never replace it.
        guard renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw Failure.exists }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        installed = true
    }
}
