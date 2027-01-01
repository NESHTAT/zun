import Foundation
import Darwin
import AppKit

// Keep both directories on the same volume. Only exchange two complete,
// verified bundles; never remove the installed app before launching its replacement.
struct AppUpdate {
    enum Failure: Error { case incompatibleWorkspace }
    let app, stage: URL
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
    }
    private let original, replacement: Identity
    var candidate: URL { stage.appendingPathComponent("ZUN.app") }

    private static func inode(_ path: URL) throws -> Identity {
        var metadata = stat()
        guard lstat(path.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid() else { throw CocoaError(.fileWriteNoPermission) }
        return Identity(device: metadata.st_dev, inode: metadata.st_ino)
    }

    private static func run(_ tool: String, _ arguments: [String], timeout: Duration) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        _ = try await DiagnosticReport.run(process, limit: 64 * 1024, timeout: timeout)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    static func validate(_ app: URL, tag: String, timeout: Duration = .seconds(30)) async throws {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "ru.neshtat.zun.studio",
              info["CFBundleExecutable"] as? String == "ZunStudio",
              let version = info["CFBundleGetInfoString"] as? String,
              StudioUpdate.currentTag(version) == tag else { throw CocoaError(.fileReadCorruptFile) }
        try await run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], timeout: timeout)
    }

    static func prepare(app: URL, current: String, release: StudioUpdate, zip: URL,
                        extractionTimeout: Duration = .seconds(60)) async throws -> Self {
        try Task.checkCancellation()
        let fs = FileManager.default
        guard app.lastPathComponent == "ZUN.app", app.resolvingSymlinksInPath().path == app.path,
              let selected = try StudioUpdate.newest(JSONEncoder().encode([release]), current: current, skipped: nil),
              selected.package != nil else { throw CocoaError(.fileReadCorruptFile) }
        let original = try inode(app)
        try await validate(app, tag: current)
        let stage = app.deletingLastPathComponent().appendingPathComponent(".zun-\(UUID().uuidString).noindex")
        try fs.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let copy = stage.appendingPathComponent("release.zip")
            try fs.copyItem(at: zip, to: copy)
            try Task.checkCancellation()
            try selected.verifyArchive(copy)
            try await run("/usr/bin/ditto", ["-x", "-k", copy.path, stage.path], timeout: extractionTimeout)
            let next = stage.appendingPathComponent("ZUN.app")
            let replacement = try inode(next)
            try await validate(next, tag: selected.tag_name)
            do {
                let data = try Data(contentsOf: next.appendingPathComponent("Contents/Info.plist"))
                let worker = next.appendingPathComponent("Contents/Helpers/zun-qwen4")
                guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      info["ZUNWorkspaceProtocol"] as? Int == 1,
                      worker.resolvingSymlinksInPath().path == worker.path,
                      fs.isExecutableFile(atPath: worker.path) else { throw Failure.incompatibleWorkspace }
            }
            try fs.removeItem(at: copy)
            return Self(app: app, stage: stage, original: original, replacement: replacement)
        } catch {
            try? fs.removeItem(at: stage)
            throw error
        }
    }

    func exchange(rollback: Bool = false) throws {
        guard try Self.inode(app) == (rollback ? replacement : original),
              try Self.inode(candidate) == (rollback ? original : replacement),
              renamex_np(app.path, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    @MainActor
    func launch(_ config: NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication {
        config.createsNewApplicationInstance = true
        let next = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        // Launch Services may report /private/var for an app opened via /var.
        // Check the actual directory, not the spelling of its path.
        guard next.processIdentifier != getpid(), let opened = next.bundleURL,
              try Self.inode(opened) == replacement,
              next.bundleIdentifier == "ru.neshtat.zun.studio" else { throw CocoaError(.executableLoad) }
        let deadline = ContinuousClock.now + .seconds(30)
        while !next.isFinishedLaunching && !next.isTerminated && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        try await Task.sleep(for: .seconds(2))
        guard !next.isTerminated, next.isFinishedLaunching else {
            if !next.isTerminated { next.terminate() }
            throw CocoaError(.executableLoad)
        }
        return next
    }

    // On a failed rollback the staged bundle is the only copy of the old app.
    func discard(afterSuccess: Bool = false) {
        guard (try? Self.inode(app)) == (afterSuccess ? replacement : original),
              (try? Self.inode(candidate)) == (afterSuccess ? original : replacement) else { return }
        try? FileManager.default.removeItem(at: stage)
    }
}
