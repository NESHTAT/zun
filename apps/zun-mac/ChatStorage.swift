import Foundation
import Darwin

// Persist completed turns only, using the same reasoning-free format as manual export.
enum ChatStorage {
    static let maximum = 8_388_608
    static var folder: URL {
        URL.applicationSupportDirectory.appendingPathComponent("ZUN Studio/Chats", isDirectory: true)
    }

    static func readText(_ url: URL, limit: Int = 8192) throws -> String {
        guard url.isFileURL, !url.lastPathComponent.hasPrefix("."),
              ["txt", "md", "csv", "swift", "rs", "py"].contains(url.pathExtension.lowercased()),
              !url.standardizedFileURL.pathComponents.contains(where: { $0.hasPrefix(".") }),
              url.standardizedFileURL.path == url.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let data = try readFile(url, limit: limit)
        guard !data.isEmpty, !data.contains(0), let value = String(data: data, encoding: .utf8) else {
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

    static func load(in root: URL = folder) throws -> [ChatRecord] {
        let file = root.appendingPathComponent("history.json")
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return [] }
            throw CocoaError(.fileReadNoPermission)
        }
        guard info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let records = try JSONDecoder().decode([ChatRecord].self, from: readFile(file, limit: maximum))
        guard records.allSatisfy({ !$0.messages.isEmpty && $0.messages.allSatisfy {
            $0.role == "user" || $0.role == "assistant"
        } }) else { throw CocoaError(.fileReadCorruptFile) }
        return records
    }

    static func encode(_ records: [ChatRecord]) throws -> Data {
        let data = try JSONEncoder().encode(records)
        guard data.count <= maximum else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    static func save(_ records: [ChatRecord], in root: URL = folder) throws {
        let data = try encode(records)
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
        guard rename(temp.path, root.appendingPathComponent("history.json").path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
