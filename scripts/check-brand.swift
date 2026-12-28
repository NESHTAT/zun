import AppKit

// Use only window metadata. The menu bar item lives above the normal window layer.
func hasVisibleWindow(_ pid: pid_t) -> Bool {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else {
        fatalError("WindowServer metadata unavailable")
    }
    return windows.contains {
        $0[kCGWindowOwnerPID as String] as? pid_t == pid &&
        $0[kCGWindowLayer as String] as? Int == 0
    }
}

// Only launch the freshly unpacked application on an ephemeral CI runner.
guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { exit(2) }
let app = URL(fileURLWithPath: "target/unpacked/ZUN.app", isDirectory: true).standardizedFileURL
let config = NSWorkspace.OpenConfiguration()
let models = URL(fileURLWithPath: "target/empty-models", isDirectory: true).standardizedFileURL
guard (try? FileManager.default.contentsOfDirectory(atPath: models.path))?.isEmpty == true else { exit(2) }
config.environment = ["ZUN_MODELS": models.path]
config.arguments = ["-disableReleaseChecks", "YES"]
config.createsNewApplicationInstance = true
config.activates = true
NSWorkspace.shared.openApplication(at: app, configuration: config) { running, error in
    guard let running, error == nil, running.bundleURL?.standardizedFileURL == app else { exit(3) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
        let valid = running.isFinishedLaunching && !running.isTerminated &&
            running.localizedName == "ZUN" && running.bundleIdentifier == "ru.neshtat.zun.studio"
        guard valid, !hasVisibleWindow(running.processIdentifier) else {
            print("Expected ZUN to launch without a visible window")
            _ = running.terminate()
            exit(4)
        }
        let reopen = NSWorkspace.OpenConfiguration()
        reopen.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: app, configuration: reopen) { reopened, error in
            guard error == nil, reopened?.processIdentifier == running.processIdentifier else {
                _ = running.terminate()
                exit(6)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let quiet = !running.isTerminated && !hasVisibleWindow(running.processIdentifier)
                print(quiet ? "Quiet launch and reopen passed" : "Expected a quiet reopen")
                _ = running.terminate()
                exit(quiet ? 0 : 7)
            }
        }
    }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 45) { exit(5) }
RunLoop.main.run()
