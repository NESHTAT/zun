import Foundation
import AppKit

// Two real release archives, always installed under a disposable directory.
@main
enum UpdateSwap {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Update check: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        let args = CommandLine.arguments
        let fs = FileManager.default
        let folder = fs.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("swap-\(UUID().uuidString).noindex")
        try fs.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: folder) }
        let initial = Process()
        initial.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        initial.arguments = ["-x", "-k", args[1], folder.path]
        try initial.run()
        initial.waitUntilExit()
        precondition(initial.terminationStatus == 0)
        let app = folder.appendingPathComponent("ZUN.app")
        let info = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as! [String: Any]
        let current = StudioUpdate.currentTag(plist["CFBundleGetInfoString"] as! String)!
        let feed = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let next = try StudioUpdate.newest(feed, current: current, skipped: nil)!
        let zip = URL(fileURLWithPath: args[3])
        if args.contains("--github") { try await next.confirmForInstall(current: current) }
        if args.contains("--reject-workspace") {
            do {
                let invalid = try await AppUpdate.prepare(app: app, current: current, release: next, zip: zip)
                invalid.discard()
                fatalError("accepted incompatible workspace update")
            } catch AppUpdate.Failure.incompatibleWorkspace {
                try await AppUpdate.validate(app, tag: current)
                print("Incomplete package rejected before exchange")
                return
            }
        }
        let before = try fs.attributesOfItem(atPath: app.path)[.systemFileNumber] as! NSNumber
        do {
            try await AppUpdate.validate(app, tag: current, timeout: .zero)
            fatalError("accepted expired signature check")
        } catch let error as URLError where error.code == .timedOut {}
        do {
            _ = try await AppUpdate.prepare(app: app, current: current, release: next, zip: zip,
                                            extractionTimeout: .zero)
            fatalError("accepted expired extraction")
        } catch let error as URLError where error.code == .timedOut {}
        let remaining = try fs.contentsOfDirectory(atPath: folder.path)
        let after = try fs.attributesOfItem(atPath: app.path)[.systemFileNumber] as! NSNumber
        precondition(remaining == ["ZUN.app"] && before == after)
        try await AppUpdate.validate(app, tag: current)
        print("Signature and extraction timeouts preserved original app and cleared staging")
        let update = try await AppUpdate.prepare(app: app, current: current, release: next, zip: zip)
        try update.exchange()
        try await AppUpdate.validate(app, tag: next.tag_name)
        update.discard()
        try await AppUpdate.validate(update.candidate, tag: current)
        try update.exchange(rollback: true)
        try await AppUpdate.validate(app, tag: current)
        update.discard()
        precondition(!fs.fileExists(atPath: update.stage.path))
        do {
            _ = try await AppUpdate.prepare(app: app, current: current, release: next, zip: URL(fileURLWithPath: args[1]))
            fatalError("accepted wrong archive")
        } catch { try await AppUpdate.validate(app, tag: current) }
        let damaged = folder.appendingPathComponent("damaged.zip")
        var bytes = try Data(contentsOf: zip)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: damaged)
        do {
            _ = try await AppUpdate.prepare(app: app, current: current, release: next, zip: damaged)
            fatalError("accepted same-size corruption")
        } catch let error as URLError where error.code == .cannotDecodeContentData {
            try await AppUpdate.validate(app, tag: current)
        }
        let preserved = try fs.attributesOfItem(atPath: app.path)[.systemFileNumber] as! NSNumber
        precondition(before == preserved)
        try fs.removeItem(at: damaged)
        print("Same-size corruption rejected, original inode and signature verified")
        let retry = try await AppUpdate.prepare(app: app, current: current, release: next, zip: zip)
        try retry.exchange()
        if ProcessInfo.processInfo.environment["ZUN_TEST_UPDATE_LAUNCH"] == "1" {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.arguments = ["-disableReleaseChecks", "YES", "-saveLocalChats", "NO"]
            config.environment = ["ZUN_MODELS": folder.appendingPathComponent("empty").path]
            let running = try await retry.launch(config)
            precondition(running.terminate())
            let deadline = ContinuousClock.now + .seconds(15)
            while !running.isTerminated && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            precondition(running.isTerminated)
            print("Replacement launched and quit at the expected location")
        }
        retry.discard(afterSuccess: true)
        try await AppUpdate.validate(app, tag: next.tag_name)
        let entries = try fs.contentsOfDirectory(atPath: folder.path)
        precondition(entries == ["ZUN.app"])
        print("Verified \(current) → \(next.tag_name), rollback, wrong ZIP rejection and retry")
    }
}
