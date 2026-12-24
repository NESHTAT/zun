import SwiftUI

@MainActor let fox = NSImage(size: NSSize(width: 20, height: 20))

@main
enum MiraiSmoke {
    @MainActor static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Mirai: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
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
        let install = ProcessInfo.processInfo.environment["ZUN_TEST_MIRAI_INSTALL"] == "1"
        let models = ProcessInfo.processInfo.environment["ZUN_MODELS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        catalog.refresh(directory: models)
        try await wait { !catalog.busy }
        if install {
            guard let models, name == Mirai.standard, catalog.root?.standardizedFileURL == models.standardizedFileURL,
                  catalog.models.isEmpty, catalog.ggufs.isEmpty, !catalog.busy,
                  Mirai.assets.filter(\.resumable).allSatisfy({ asset in
                      (try? WeightTransfer.saved(WeightTransfer.path(models, asset), size: asset.size)) == asset.size
                  }) else { throw URLError(.fileDoesNotExist) }
            runtime.draft = "Unsent"
            catalog.libraryOpen = true
            guard catalog.hasPausedTransfer, catalog.downloadName == Mirai.standard else {
                throw ModelCLI.Failure(error: "The library did not recover the Qwen4 transfer")
            }
            catalog.resumeDownload()
            try await wait { catalog.progress == nil && !catalog.busy }
            guard catalog.downloadError.isEmpty, !catalog.libraryOpen, catalog.selection == name,
                  runtime.draft == "Unsent", runtime.child == nil, runtime.canSubmit(catalog) else {
                throw ModelCLI.Failure(error: catalog.downloadError + (catalog.message ?? "Installation failed"))
            }
            print("Installation verified, chat selected, unsent draft preserved")
            catalog.refresh(directory: models)
            try await wait { !catalog.busy }
            guard catalog.selection == name else { throw URLError(.fileDoesNotExist) }
            if ProcessInfo.processInfo.environment["ZUN_TEST_INSTALL_ONLY"] == "1" { return }
        } else {
            catalog.select(name, remember: false)
            try await wait { !catalog.busy }
        }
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
