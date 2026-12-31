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
        reject { try operation(zip, running: true).install(expected: nil, report: skip) }
        try Data([0]).write(to: other)
        reject { _ = try installer.inspect() }
        try fs.removeItem(at: other)
        let corrupt = home.appendingPathComponent("bad.zip")
        try Data([0]).write(to: corrupt)
        reject { try operation(corrupt).install(expected: nil, report: skip) }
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
        reject { try installer.install(expected: nil, report: skip) }
        try installer.install(expected: previous, report: skip)
        try installer.verifyInstalled()
        let backups = try fs.contentsOfDirectory(atPath: home.appendingPathComponent("Library/Application Support/ZUN/Retired-interfaces.noindex").path)
        precondition(backups.count == 1 && backups[0].hasSuffix(".zip"))
        let backup = home.appendingPathComponent("Library/Application Support/ZUN/Retired-interfaces.noindex")
            .appendingPathComponent(backups[0])
        let restore = home.appendingPathComponent("restore")
        try run("/usr/bin/ditto", ["-x", "-k", backup.path, restore.path])
        let restored = restore.appendingPathComponent("ZUN.app")
        try run("/usr/bin/diff", ["-qr", reference.path, restored.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", restored.path])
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
