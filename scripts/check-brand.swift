import AppKit

// Only launch the freshly unpacked application on an ephemeral CI runner.
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { exit(2) }
let app = URL(fileURLWithPath: "target/unpacked/ZUN.app", isDirectory: true).standardizedFileURL
let config = NSWorkspace.OpenConfiguration()
let models = URL(fileURLWithPath: "target/empty-models", isDirectory: true).standardizedFileURL
guard (try? FileManager.default.contentsOfDirectory(atPath: models.path))?.isEmpty == true else { exit(2) }
config.environment = ["ZUN_MODELS": models.path]
config.arguments = ["-disableReleaseChecks", "YES"]
config.createsNewApplicationInstance = true
config.activates = false
NSWorkspace.shared.openApplication(at: app, configuration: config) { running, error in
    guard let running, error == nil, running.bundleURL?.standardizedFileURL == app else { exit(3) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
        let valid = running.isFinishedLaunching && !running.isTerminated &&
            running.localizedName == "ZUN" && running.bundleIdentifier == "ru.neshtat.zun.studio"
        _ = running.terminate()
        exit(valid ? 0 : 4)
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 45) { exit(5) }
RunLoop.main.run()
