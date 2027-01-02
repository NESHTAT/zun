import Foundation
import Darwin

// Keep only content-addressed weights across interruptions, never signed URLs.
final class WeightTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Failure = InklingSource.Failure
    let asset: InklingSource.Asset
    private let file: FileHandle
    private let report: @Sendable (Int64) -> Void
    private let completion: CheckedContinuation<Void, Error>
    // URLSession delivers these callbacks serially.
    private var offset: Int64
    private var failure: Error?
    private var accepted = false

    static func path(_ root: URL, _ asset: InklingSource.Asset) -> URL {
        root.appendingPathComponent(".zun-\(asset.hash).partial")
    }

    static func saved(_ url: URL, size: Int64) throws -> Int64 {
        try snapshot(url, size: size)?.size ?? 0
    }

    static func snapshot(_ url: URL, size: Int64) throws -> ModelFileStamp? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.integrity
        }
        guard valid(st, size) else { throw Failure.integrity }
        return try ModelFileStamp(st)
    }

    private static func valid(_ st: stat, _ size: Int64) -> Bool {
        (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == geteuid() && st.st_nlink == 1 &&
            st.st_size >= 0 && st.st_size <= size
    }

    static func discard(_ root: URL, asset: InklingSource.Asset, expected: ModelFileStamp? = nil) throws {
        guard asset.resumable else { throw Failure.integrity }
        let url = path(root, asset)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw Failure.integrity
        }
        defer { close(fd) }
        if let expected, try ModelFileStamp(descriptor: fd) != expected { throw Failure.integrity }
        try checkIdentity(fd, url, asset.size)
        guard unlink(url.path) == 0 else { throw Failure.integrity }
    }

    @discardableResult
    private static func checkIdentity(_ fd: Int32, _ url: URL, _ size: Int64) throws -> Int64 {
        var held = stat(), named = stat()
        guard fstat(fd, &held) == 0, valid(held, size),
              lstat(url.path, &named) == 0, held.st_dev == named.st_dev,
              held.st_ino == named.st_ino else { throw Failure.integrity }
        return held.st_size
    }

    private init(asset: InklingSource.Asset, file: FileHandle, offset: Int64,
                 completion: CheckedContinuation<Void, Error>, report: @escaping @Sendable (Int64) -> Void) {
        self.asset = asset
        self.file = file
        self.offset = offset
        self.completion = completion
        self.report = report
    }

    static func fetch(session: URLSession, url: URL, asset: InklingSource.Asset, partial: URL,
                      snapshot: ModelFileStamp?, destination: URL? = nil, retries: Int = 3,
                      pause: InklingSource.Pause = .init(),
                      report: @escaping @Sendable (Int64) -> Void) async throws {
        // A missing prefix invalidates the disk budget. Do not recreate it as an empty file.
        let create = snapshot == nil ? O_CREAT | O_EXCL : 0
        let fd = open(partial.path, O_RDWR | create | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw Failure.integrity }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        if let snapshot, try ModelFileStamp(descriptor: fd) != snapshot { throw Failure.integrity }
        // Remove an active download before releasing its lock, never by reopening the name.
        defer {
            if Task.isCancelled, !pause.requested,
               (try? checkIdentity(fd, partial, asset.size)) != nil {
                _ = unlink(partial.path)
            }
        }
        // Keep the exclusive lock across retries. Resume from the bytes actually
        // written, not the last (throttled) progress update or a signed CDN URL.
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let start = try checkIdentity(fd, partial, asset.size)
            // External writes can change the length without moving our file offset.
            let expected = attempt == 0 ? (snapshot?.size ?? 0) : try Int64(file.offset())
            guard start == expected else { throw Failure.integrity }
            report(start)
            if start == asset.size { break }
            try file.seek(toOffset: UInt64(start))
            var request = URLRequest(url: url)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if start > 0 { request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
            let task = session.dataTask(with: request)
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                        task.delegate = WeightTransfer(asset: asset, file: file, offset: start,
                                                       completion: continuation, report: report)
                        task.resume()
                    }
                } onCancel: { task.cancel() }
                break
            } catch let error as URLError where attempt < retries &&
                [.timedOut, .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed].contains(error.code) {
                try await Task.sleep(for: .milliseconds(500 << attempt))
                attempt += 1
            }
        }
        try Task.checkCancellation()
        // A lock follows the inode, not its name. Hash the locked file itself.
        try checkIdentity(fd, partial, asset.size)
        do { try asset.verify(file) }
        catch Failure.integrity {
            try checkIdentity(fd, partial, asset.size)
            try file.truncate(atOffset: 0)
            throw Failure.integrity
        }
        try Task.checkCancellation()
        try checkIdentity(fd, partial, asset.size)
        if let destination {
            try FileManager.default.moveItem(at: partial, to: destination)
            try checkIdentity(fd, destination, asset.size)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard InklingSource.trusted(request) else { completionHandler(nil); return }
        var next = request
        next.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { next.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity",
              http.expectedContentLength < 0 || http.expectedContentLength == asset.size - offset,
              offset == 0 ? http.statusCode == 200 :
                (http.statusCode == 206 && http.value(forHTTPHeaderField: "Content-Range") ==
                    "bytes \(offset)-\(asset.size - 1)/\(asset.size)") else {
            failure = Failure.server
            completionHandler(.cancel)
            return
        }
        accepted = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard accepted, data.count <= asset.size - offset else { throw Failure.integrity }
            try file.write(contentsOf: data)
            let old = offset
            offset += Int64(data.count)
            if offset == asset.size || offset >> 23 != old >> 23 { report(offset) }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let cause = failure ?? error { completion.resume(throwing: cause) }
        else if !accepted { completion.resume(throwing: Failure.server) }
        else if offset < asset.size { completion.resume(throwing: URLError(.networkConnectionLost)) }
        else { completion.resume() }
    }
}
