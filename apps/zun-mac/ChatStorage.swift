import Foundation
import Darwin

// Persist completed turns only, using the same reasoning-free format as manual export.
enum ChatStorage {
    static let maximum = 8_388_608
    static var folder: URL {
        URL.applicationSupportDirectory.appendingPathComponent("ZUN Studio/Chats", isDirectory: true)
    }

    static func validateAttachment(_ url: URL, extensions: [String]) throws {
        guard url.isFileURL, !url.lastPathComponent.hasPrefix("."),
              extensions.contains(url.pathExtension.lowercased()),
              !url.standardizedFileURL.pathComponents.contains(where: { $0.hasPrefix(".") }),
              url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
    }

    static func readText(_ url: URL, limit: Int = 8192, allowEmpty: Bool = false) throws -> String {
        try validateAttachment(url, extensions: ["txt", "md", "csv", "swift", "rs", "py"])
        let data = try readFile(url, limit: limit)
        guard allowEmpty || !data.isEmpty, !data.contains(0), let value = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    static func readFile(_ url: URL, limit: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit, bytes.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }

    static func privateData(_ file: URL) throws -> Data? {
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadNoPermission)
        }
        guard info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try readFile(file, limit: maximum)
    }

    static func load(in root: URL = folder) throws -> [ChatRecord] {
        guard let data = try privateData(root.appendingPathComponent("history.json")) else { return [] }
        return try decode(data, local: true)
    }

    static func decode(_ data: Data, local: Bool = false) throws -> [ChatRecord] {
        var records = try JSONDecoder().decode([ChatRecord].self, from: data)
        guard records.allSatisfy({ !$0.messages.isEmpty && $0.messages.allSatisfy {
            $0.role == "user" || $0.role == "assistant"
        } }) else { throw CocoaError(.fileReadCorruptFile) }
        // Scope identities to this import, even when the same file is imported twice.
        var groups: [Int: (family: UUID, index: Int)] = [:]
        var answers: [ChatRecord.Link: (UUID, String)] = [:]
        for i in records.indices {
            if !local {
                records[i].projectID = nil
                records[i].lastReplyAt = nil
            }
            for (index, link) in records[i].versions ?? [:] {
                guard link.group >= 0, (0..<records.count).contains(link.rank),
                      records[i].messages.indices.contains(index), index > 0,
                      records[i].messages[index-1].role == "user",
                      records[i].messages[index].role == "assistant" else { throw CocoaError(.fileReadCorruptFile) }
                let message = records[i].messages[index]
                let group = groups[link.group] ?? (UUID(), index)
                let answer = answers[link] ?? (message.id, message.content)
                guard group.1 == index, answer.1 == message.content else { throw CocoaError(.fileReadCorruptFile) }
                groups[link.group] = group
                answers[link] = answer
                records[i].restore(index, family: group.0, id: answer.0, rank: link.rank)
            }
            records[i].versions = nil
        }
        return records
    }

    static func encode(_ records: [ChatRecord]) throws -> Data {
        let data = try export(records, local: true)
        guard data.count <= maximum else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    static func export(_ records: [ChatRecord], local: Bool = false) throws -> Data {
        // A shared prefix can have several continuations even with a single version.
        var families: [UUID: [UUID: Message]] = [:]
        var shared = Set<UUID>()
        for record in records {
            for answer in record.messages where answer.role == "assistant" {
                if families[answer.family] != nil { shared.insert(answer.family) }
                families[answer.family, default: [:]][answer.id] = answer
            }
        }
        var links: [UUID: ChatRecord.Link] = [:]
        for family in shared {
            guard let variants = families[family] else { continue }
            let group = links.count
            for (rank, answer) in variants.values.sorted(by: Message.older).enumerated() {
                links[answer.id] = .init(group: group, rank: rank)
            }
        }
        let archive = records.map { record in
            var copy = record
            if !local {
                copy.projectID = nil
                copy.lastReplyAt = nil
            }
            var versions: [Int: ChatRecord.Link] = [:]
            for (index, message) in record.messages.enumerated() {
                if let link = links[message.id] { versions[index] = link }
            }
            copy.versions = versions.isEmpty ? nil : versions
            return copy
        }
        return try JSONEncoder().encode(archive)
    }

    static func save(_ records: [ChatRecord], in root: URL = folder) throws {
        try writePrivate(encode(records), to: root.appendingPathComponent("history.json"))
    }

    static func writePrivate(_ data: Data, to file: URL) throws {
        guard data.count <= maximum else { throw CocoaError(.fileWriteOutOfSpace) }
        let root = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw CocoaError(.fileWriteNoPermission) }
        let temp = root.appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(temp.path) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temp.path, file.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
