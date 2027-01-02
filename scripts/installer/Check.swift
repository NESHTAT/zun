import Foundation
import CryptoKit

enum Payload {
    static let tag = "v0.1.0-alpha.16"
    static let pins = [
        16: "6b0e5de2bed5fe5e0c920329acae6834b491da5e7cd7e45b4b67e7c3466ab548",
        20: "a4d32983cdc6a15ca61fb0b410a12f001500132361748edc070061c7e2dfe4e9",
        21: "e9d37375321424fbdeb039cdb0c8604b740ff8340b68adf9a1f691c9d190876d",
        22: "9b7217712746a9022fa0e50c8936af4424e85c011567709c2042b9d7e7755e2b",
        23: "54d84fc9fb13cb2916ef72484fa251457078987e6e37201c1c852179903a9893",
        24: "39d5386df8ebe7187a1ad9a8c2859ace9a1bd802bcc8e13dc844b18b9a9f8df2",
        25: "69ccce458aa71d56615e6a5e32a6fdd322f579b3323baea2810b285ede876f49",
        26: "47491d040751d58590363421cba6f3dd7112fed64abec4cb1a7f2641bd2a40c1",
        27: "cf3230c1bcad01811ce4d4ba2857e5971c75451034285d93e6d691b5ea8a5715",
        28: "ff93fc52e4a31c229414bb4c2fa729692002078a4d4684a9b1c75b15adfaaf35",
        29: "8a50f00ccef0d08add6f8035f53df604134b050338016d881626f6392c7f8aab",
        30: "8a453e54bf52494b87f993b7f8ea430c2c707c2fec2b1ce971b8865c8b58d08b"
    ]
    // Keep the original two-archive invocation pinned to build 22.
    static let build = CommandLine.arguments.count == 3 ? 22 : Int(CommandLine.arguments[3]) ?? 0
    // Test harness only. An explicit digest cannot replace an archived pin
    // or relabel an older ZIP as a new candidate.
    static var targetDigest: String? {
        guard CommandLine.arguments.count == 5 else { return pins[build] }
        let value = CommandLine.arguments[4]
        guard build > (pins.keys.max() ?? 0), build < Int.max,
              value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !pins.values.contains(value) else { return nil }
        return value
    }
    static var sha: String { targetDigest ?? "" }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

@main enum Check {
    static func main() throws {
        guard (3...5).contains(CommandLine.arguments.count), Payload.build >= 22,
              let digestForTarget = Payload.targetDigest else {
            FileHandle.standardError.write(Data("Usage: check NEW.zip OLD.zip [TARGET_BUILD [CANDIDATE_SHA256]]\n".utf8))
            exit(2)
        }
        let zip = URL(fileURLWithPath: CommandLine.arguments[1])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let digest = Payload.digest(bytes)
        guard try Payload.digest(Data(contentsOf: zip)) == digestForTarget,
              let build = Payload.pins.first(where: { $0.value == digest })?.key,
              build < Payload.build else {
            FileHandle.standardError.write(Data("Expected verified target ZIP and an older pinned archive\n".utf8))
            exit(2)
        }
        let fs = FileManager.default
        let home = fs.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("\(UUID()).noindex")
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let other = home.appendingPathComponent("global")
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
        // Extract the exact bytes verified above, even if the input path was replaced.
        let old = home.appendingPathComponent("previous.zip")
        try bytes.write(to: old)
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
        for step in [Install.Step.extract, .signature, .backup, .checkBackup, .finalSignature] {
            var limited = installer
            limited.timeout = { $0 == step ? .seconds(0) : installer.timeout($0) }
            do {
                try limited.install(expected: previous, report: skip)
                fatalError("Accepted expired step \(step)")
            } catch let failure as Install.Failure {
                precondition(failure.localizedDescription.contains("Время ожидания"))
            }
            let current = try installer.inspect()
            let files = try fs.contentsOfDirectory(atPath: installer.folder.path)
            let saved = try fs.contentsOfDirectory(atPath: backupFolder.path)
            // Only the last step runs after a verified backup and atomic swap.
            precondition(current == previous && files == ["ZUN.app"])
            precondition(saved.contains(beforeRetry[0]) && saved.allSatisfy { $0.hasSuffix(".zip") })
            precondition(saved.count == (step == .finalSignature ? 2 : 1))
            try run("/usr/bin/diff", ["-qr", reference.path, installer.app.path])
            print("Timeout preserved previous app and verified backups:", step)
        }
        try installer.install(expected: previous, report: skip)
        try installer.verifyInstalled()
        let backups = try fs.contentsOfDirectory(atPath: backupFolder.path)
        precondition(backups.count == 3 && backups.contains(beforeRetry[0]))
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
