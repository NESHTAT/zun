import SwiftUI

@MainActor let fox = NSImage(size: NSSize(width: 20, height: 20))

@main
enum MiraiSmoke {
    @MainActor static func main() async throws {
        let name = CommandLine.arguments[1]
        guard Mirai.names.contains(name), Mirai.worker != nil else { throw URLError(.unsupportedURL) }
        UserDefaults.standard.register(defaults: ["studioMode": "balance"])
        let catalog = Catalog()
        let runtime = Runtime()
        catalog.chatRuntime = runtime
        defer { runtime.stop() }
        func wait(_ done: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(180)
            while !done() {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(100))
            }
            if !runtime.problem.isEmpty { throw ModelCLI.Failure(error: runtime.problem) }
        }
        catalog.refresh()
        try await wait { !catalog.busy }
        catalog.select(name, remember: false)
        try await wait { !catalog.busy }
        guard catalog.mirai, runtime.canSubmit(catalog) else { throw URLError(.cannotLoadFromNetwork) }
        runtime.limit = 64
        runtime.effort = "disabled"
        for (index, pair) in [("Only a digit: 2+2?", "4"), ("Add one. Only a digit.", "5")].enumerated() {
            runtime.draft = pair.0
            runtime.submitDraft(catalog)
            try await wait { runtime.pendingQuestion == nil && !runtime.asking && (runtime.ready || runtime.child == nil) }
            guard runtime.activeMode == .balance, runtime.messages.count == 2 * (index + 1),
                  runtime.messages.last?.content.trimmingCharacters(in: .whitespacesAndNewlines) == pair.1 else {
                throw URLError(.badServerResponse)
            }
            print("Turn \(index + 1) OK, cached: \(runtime.session.cached)")
        }
        guard runtime.session.cached > 0 else { throw URLError(.cannotDecodeContentData) }
        runtime.stop()
        try await wait { runtime.child == nil }
    }
}
