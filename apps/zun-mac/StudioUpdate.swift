import Foundation

struct StudioUpdate: Codable {
    struct Asset: Codable {
        let name, state: String
        let digest: String?
        let size: Int?
    }
    let tag_name: String
    let draft, prerelease: Bool
    let body: String?
    let assets: [Asset]

    var version: String { String(tag_name.dropFirst()) }
    var filename: String { "ZUN-\(version)-macos-arm64.zip" }
    var package: Asset? {
        assets.first {
            guard $0.state == "uploaded", $0.name == filename, let size = $0.size,
                  (1...536870912).contains(size), let digest = $0.digest,
                  digest.hasPrefix("sha256:"), digest.utf8.count == 71 else { return false }
            return digest.dropFirst(7).allSatisfy { "0123456789abcdef".contains($0) }
        }
    }

    func notes(inRussian: Bool) -> String {
        let raw = String((body ?? "").prefix(16000)).replacingOccurrences(of: "\r\n", with: "\n")
        let lines = raw.components(separatedBy: "\n")
        let wanted = inRussian ? "### Русский" : "### English"
        guard let start = lines.firstIndex(of: wanted) else { return raw }
        return lines.dropFirst(start + 1).prefix { !$0.hasPrefix("### ") }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var download: URL? {
        guard Self.key(tag_name) != nil else { return nil }
        return URL(string: "https://github.com/NESHTAT/zun/releases/download/\(tag_name)/\(filename)")
    }

    static func currentTag(_ info: String) -> String? {
        for prefix in ["ZUN Studio ", "ZUN "] where info.hasPrefix(prefix) {
            let version = String(info.dropFirst(prefix.count))
            let tag = version.hasPrefix("v") ? version : "v" + version
            return key(tag) == nil ? nil : tag
        }
        return nil
    }

    // Only canonical ZUN tags. Compare numeric parts, not strings (alpha.10 > alpha.9).
    static func key(_ tag: String) -> [Int]? {
        guard tag.first == "v", tag.utf8.count < 64 else { return nil }
        let parts = tag.dropFirst().components(separatedBy: "-alpha.")
        guard parts.count <= 2 else { return nil }
        let values = parts[0].components(separatedBy: ".")
        guard values.count == 3 else { return nil }
        var result = [Int]()
        for component in values + Array(parts.dropFirst()) {
            guard let n = Int(component), n >= 0, String(n) == component else { return nil }
            result.append(n)
        }
        if parts.count == 1 { result += [1, 0] } else { result.insert(0, at: 3) }
        return result
    }

    static func newest(_ data: Data, current: String, skipped: String?) throws -> Self? {
        guard var best = key(current) else { return nil }
        var choice: Self?
        for release in try JSONDecoder().decode([Self].self, from: data) {
            guard !release.draft, let rank = key(release.tag_name), best.lexicographicallyPrecedes(rank),
                  current.contains("-alpha.") || (!release.prerelease && !release.tag_name.contains("-alpha.")) else { continue }
            let files = Set(release.assets.filter { $0.state == "uploaded" }.map(\.name))
            guard files.contains(release.filename), files.contains("SHA256SUMS.txt") else { continue }
            best = rank
            choice = release
        }
        return choice?.tag_name == skipped ? nil : choice
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func fetch() async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpAdditionalHeaders = ["User-Agent": "ZUN"]
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://api.github.com/repos/NESHTAT/zun/releases?per_page=20")!
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2_097_152 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}
