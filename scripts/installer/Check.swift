import Foundation
import CryptoKit

enum Payload {
    static let tag = "v0.1.0-alpha.16"
    static let build = 22
    static let sha = "9b7217712746a9022fa0e50c8936af4424e85c011567709c2042b9d7e7755e2b"
}

@main enum Check {
    static func main() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("\(UUID()).noindex")
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let other = home.appendingPathComponent("global")
        let zip = URL(fileURLWithPath: CommandLine.arguments[1])
        func operation(_ payload: URL, running: Bool = false) -> Install {
            Install(home: home, systemApp: other, archive: payload, running: { running })
        }
        func reject(_ action: () throws -> Void) {
            do { try action(); fatalError("Expected refusal") } catch { print(error.localizedDescription) }
        }
        let installer = operation(zip)
        let skip = { (_: Double, _: String) in }
        func checkRollback(_ previous: Install.Version?) throws {
            // Corrupt a sealed resource after staging verification, without
            // changing the bundle inode or version used by the swap guards.
            var injected = false
            do {
                try installer.install(expected: previous) { progress, _ in
                    guard progress == 0.9 else { return }
                    do {
                        let stages = try fs.contentsOfDirectory(at: installer.folder, includingPropertiesForKeys: nil)
                            .filter { $0.lastPathComponent.hasPrefix(".zun-") && $0.pathExtension == "noindex" }
                        precondition(stages.count == 1)
                        let mark = stages[0].appendingPathComponent("ZUN.app/Contents/Resources/Web/mark.svg")
                        try Data("invalid".utf8).write(to: mark)
                        injected = true
                    } catch { fatalError("Cannot inject fixture fault: \(error)") }
                }
                fatalError("Accepted damaged bundle")
            } catch let failure as Install.Failure {
                precondition(injected && failure.localizedDescription.contains("проверить или скопировать"))
            }
            let current = try installer.inspect()
            let files = try fs.contentsOfDirectory(atPath: installer.folder.path)
            precondition(current == previous && files == (previous == nil ? [] : ["ZUN.app"]))
            print("Post-placement signature failure: restored previous state", previous?.build ?? 0)
        }
        reject { try operation(zip, running: true).install(expected: nil, report: skip) }
        try Data([0]).write(to: other)
        reject { _ = try installer.inspect() }
        try fs.removeItem(at: other)
        let corrupt = home.appendingPathComponent("bad.zip")
        try Data([0]).write(to: corrupt)
        reject { try operation(corrupt).install(expected: nil, report: skip) }
        try checkRollback(nil)
        try installer.install(expected: nil, report: skip)
        try installer.verifyInstalled()
        reject { try installer.install(expected: installer.inspect(), report: skip) }
        try fs.removeItem(at: installer.app)
        try fs.createSymbolicLink(at: installer.app, withDestinationURL: corrupt)
        reject { _ = try installer.inspect() }
        try fs.removeItem(at: installer.app)
        let old = URL(fileURLWithPath: CommandLine.arguments[2])
        let bytes = try Data(contentsOf: old)
        let pins = [
            "6b0e5de2bed5fe5e0c920329acae6834b491da5e7cd7e45b4b67e7c3466ab548": 16,
            "a4d32983cdc6a15ca61fb0b410a12f001500132361748edc070061c7e2dfe4e9": 20,
            "e9d37375321424fbdeb039cdb0c8604b740ff8340b68adf9a1f691c9d190876d": 21
        ]
        let digest = SHA256.hash(data: bytes).map { String(format:"%02x", $0) }.joined()
        guard let build = pins[digest] else { fatalError("Unknown previous archive") }
        func run(_ tool: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        try run("/usr/bin/ditto", ["-x", "-k", old.path, installer.folder.path])
        let reference = home.appendingPathComponent("reference")
        try run("/usr/bin/ditto", [installer.app.path, reference.path])
        let previous = try installer.inspect()
        precondition(previous?.build == build)
        precondition(previous?.tag == (build == 16 ? "v0.1.0-alpha.15" : Payload.tag))
        reject { try installer.install(expected: nil, report: skip) }
        try checkRollback(previous)
        try run("/usr/bin/diff", ["-qr", reference.path, installer.app.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", installer.app.path])
        let backupFolder = home.appendingPathComponent("Library/Application Support/ZUN/Retired-interfaces.noindex")
        let beforeRetry = try fs.contentsOfDirectory(atPath: backupFolder.path)
        precondition(beforeRetry.count == 1 && beforeRetry[0].hasSuffix(".zip"))
        try installer.install(expected: previous, report: skip)
        try installer.verifyInstalled()
        let backups = try fs.contentsOfDirectory(atPath: backupFolder.path)
        precondition(backups.count == 2 && backups.contains(beforeRetry[0]))
        for name in backups {
            let backup = backupFolder.appendingPathComponent(name)
            let restore = home.appendingPathComponent(UUID().uuidString)
            try run("/usr/bin/ditto", ["-x", "-k", backup.path, restore.path])
            let restored = restore.appendingPathComponent("ZUN.app")
            try run("/usr/bin/diff", ["-qr", reference.path, restored.path])
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", restored.path])
        }
        let files = try fs.contentsOfDirectory(atPath: installer.folder.path)
        precondition(files == ["ZUN.app"])
        let info = installer.app.appendingPathComponent("Contents/Info.plist")
        var metadata = try PropertyListSerialization.propertyList(from: Data(contentsOf: info), format: nil) as! [String:Any]
        metadata["CFBundleVersion"] = String(Payload.build + 1)
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0).write(to: info)
        reject { _ = try installer.inspect() }
        print("Fresh installation, update \(build) → \(Payload.build), backup restoration and refusals passed")
    }
}
