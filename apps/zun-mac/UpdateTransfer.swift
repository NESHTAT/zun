import SwiftUI
import CryptoKit

private final class ReleaseRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme == "https", url.port == nil,
              url.user == nil, url.password == nil,
              ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? "")
        else { completionHandler(nil); return }
        completionHandler(request)
    }
}

extension StudioUpdate {
    func savedArchive(in downloads: URL, folder: String) -> URL? {
        let prefix = "ZUN-\(version)-"
        guard download != nil, folder.hasPrefix(prefix), folder.count == prefix.count + 8,
              folder.suffix(8).allSatisfy({ "0123456789ABCDEF".contains($0) }) else { return nil }
        let directory = downloads.appendingPathComponent(folder, isDirectory: true)
        let file = directory.appendingPathComponent(filename)
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              (try? verifyArchive(file)) != nil else { return nil }
        return file
    }

    func verifyArchive(_ file: URL) throws {
        guard let asset = package, let size = asset.size,
              try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
            throw URLError(.cannotDecodeContentData)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 262144), !part.isEmpty { hash.update(data: part) }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard asset.digest == "sha256:" + hex else { throw URLError(.cannotDecodeContentData) }
    }
}

@MainActor
final class UpdateTransfer: ObservableObject {
    static let shared = UpdateTransfer()
    @Published private(set) var release: StudioUpdate?
    @Published private(set) var percent: Int?
    @Published private(set) var archive: URL?
    @Published private(set) var message = ""
    @Published private(set) var checking = false
    @Published private(set) var installing = false
    var beforeRestart: (() -> String?)?
    private var restartAfterDownload = false
    func postponeRestart() { restartAfterDownload = false }
    @Published private(set) var lastCheck = UserDefaults.standard.object(forKey: "lastReleaseCheck") as? Date
    @Published private(set) var source = StudioUpdate.Source(rawValue: UserDefaults.standard.string(forKey: "releaseSource") ?? "")
    func checked(_ source: StudioUpdate.Source) {
        self.source = source
        UserDefaults.standard.set(source.rawValue, forKey: "releaseSource")
        lastCheck = Date()
        UserDefaults.standard.set(lastCheck, forKey: "lastReleaseCheck")
    }
    private var download: URLSessionDownloadTask?
    private var generation = UUID()
    var offer: ((StudioUpdate) -> Void)?
    var preferencesChanged: (() -> Void)?

    private func restore(_ item: StudioUpdate) {
        guard let folder = UserDefaults.standard.string(forKey: "verifiedZUNFolder"),
              let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let token = generation
        Task {
            let file = await Task.detached(priority: .utility) {
                item.savedArchive(in: downloads, folder: folder)
            }.value
            guard generation == token, release?.tag_name == item.tag_name,
                  release?.package?.digest == item.package?.digest else { return }
            archive = file
            if file == nil { UserDefaults.standard.removeObject(forKey: "verifiedZUNFolder") }
        }
    }

    func remember(_ item: StudioUpdate) {
        guard !installing, percent == nil, item.download != nil else { return }
        if release?.tag_name != item.tag_name || release?.package?.digest != item.package?.digest {
            archive = nil
            restore(item)
        }
        release = item
        message = ""
        if let data = try? JSONEncoder().encode([item]) {
            UserDefaults.standard.set(data, forKey: "pendingZUNRelease")
        }
    }

    func forget() {
        guard !installing, percent == nil else { return }
        release = nil
        archive = nil
        message = ""
        UserDefaults.standard.removeObject(forKey: "pendingZUNRelease")
        UserDefaults.standard.removeObject(forKey: "verifiedZUNFolder")
    }

    func reveal() {
        guard let file = archive, let release else { return }
        Task {
            let verified = await Task.detached(priority: .utility) {
                (try? release.verifyArchive(file)) != nil
            }.value
            guard archive == file else { return }
            if verified {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } else {
                archive = nil
                UserDefaults.standard.removeObject(forKey: "verifiedZUNFolder")
                message = text("ZIP missing or changed. Download again.", "ZIP удалён или изменён. Скачайте заново.")
            }
        }
    }

    func check() {
        guard !installing, !checking, percent == nil,
              let info = Bundle.main.infoDictionary?["CFBundleGetInfoString"] as? String,
              let tag = StudioUpdate.currentTag(info) else { return }
        checking = true
        message = ""
        Task {
            defer { checking = false }
            do {
                let (data, source) = try await StudioUpdate.fetch()
                let latest = try StudioUpdate.newest(data, current: tag, skipped: nil)
                checked(source)
                if let latest {
                    if UserDefaults.standard.string(forKey: "skippedRelease") == latest.tag_name {
                        UserDefaults.standard.removeObject(forKey: "skippedRelease")
                    }
                    offer?(latest)
                } else {
                    forget()
                    message = text("Up to date", "Установлена последняя версия")
                }
            } catch { message = text("Could not check for updates. Try again or open Releases below.",
                                     "Проверка не удалась. Повторите позже или откройте «Релизы» ниже.") }
        }
    }

    func cancel() {
        generation = UUID()
        download?.cancel()
        download = nil
        percent = nil
    }

    func install(_ item: StudioUpdate) {
        guard !installing, !checking, percent == nil, let archive, let beforeRestart,
              release?.tag_name == item.tag_name, release?.package?.digest == item.package?.digest,
              let info = Bundle.main.infoDictionary?["CFBundleGetInfoString"] as? String,
              let current = StudioUpdate.currentTag(info) else { return }
        if let reason = beforeRestart() { message = reason; return }
        installing = true
        message = text("Preparing to restart…", "Подготовка к перезапуску…")
        let app = Bundle.main.bundleURL
        Task {
            defer { installing = false }
            do {
                try await item.confirmForInstall(current: current)
                let update = try await Task.detached(priority: .utility) {
                    try AppUpdate.prepare(app: app, current: current, release: item, zip: archive)
                }.value
                defer { update.discard() }
                if let reason = beforeRestart() { message = reason; return }
                try update.exchange()
                let config = NSWorkspace.OpenConfiguration()
                config.promptsUserIfNeeded = true
                do {
                    _ = try await update.launch(config)
                } catch {
                    do { try update.exchange(rollback: true) }
                    catch {
                        NSWorkspace.shared.activateFileViewerSelecting([update.candidate])
                        message = text("Restore the previous ZUN from Finder.", "Верните прежнюю версию ZUN из Finder.")
                        return
                    }
                    message = text("Couldn’t start the update. Previous version restored.",
                                   "Обновление не запустилось. Прежняя версия восстановлена.")
                    return
                }
                update.discard(afterSuccess: true)
                installing = false
                forget()
                if beforeRestart() == nil { NSApp.terminate(nil) }
                else { message = text("Update installed. Save your work and quit this window.",
                                      "Обновление установлено. Сохраните работу и закройте прежнюю версию.") }
            } catch AppUpdate.Failure.incompatibleWorkspace {
                message = text("This release lacks the required Qwen4 runtime. Keep the installed version.",
                               "В выпуске нет совместимого движка Qwen4. Текущая версия сохранена.")
            } catch {
                message = text("Couldn’t install automatically. Retry or use the ZIP in Finder.",
                               "Не удалось обновить автоматически. Повторите попытку или откройте ZIP в Finder.")
            }
        }
    }

    func start(_ item: StudioUpdate, restart: Bool = false) {
        guard !installing, percent == nil, !checking, let url = item.download else { return }
        restartAfterDownload = restart
        release = item
        archive = nil
        message = ""
        guard let size = item.package?.size else {
            message = text("Missing release metadata", "Нет данных для проверки архива")
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: ReleaseRedirect(), delegateQueue: nil)
        let token = UUID()
        generation = token
        percent = 0
        let task = session.downloadTask(with: url) { file, response, error in
            defer { session.finishTasksAndInvalidate() }
            do {
                guard error == nil, let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }
                try item.verifyArchive(file)
                let fm = FileManager.default
                let base = try fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let folder = base.appendingPathComponent("ZUN-\(item.version)-\(token.uuidString.prefix(8))")
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                let zip = folder.appendingPathComponent(item.filename)
                try fm.moveItem(at: file, to: zip)
                Task { @MainActor in
                    guard self.generation == token else {
                        try? fm.removeItem(at: zip)
                        return
                    }
                    self.archive = zip
                    UserDefaults.standard.set(folder.lastPathComponent, forKey: "verifiedZUNFolder")
                    self.percent = nil
                    self.download = nil
                    if self.restartAfterDownload { self.install(item) }
                }
            } catch {
                Task { @MainActor in
                    guard self.generation == token else { return }
                    self.percent = nil
                    self.download = nil
                    self.message = text("Download or verification failed", "Ошибка загрузки или проверки ZIP")
                }
            }
        }
        download = task
        task.resume()
        Task {
            while generation == token, download != nil {
                let bytes = task.countOfBytesReceived
                if bytes > size { task.cancel(); break }
                percent = min(99, Int(bytes) * 100 / size)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

struct UpdateRow: View {
    @ObservedObject private var transfer = UpdateTransfer.shared
    var alwaysVisible = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let percent = transfer.percent {
                HStack {
                    Text(text("Downloading ZUN", "Загрузка ZUN"))
                    Spacer()
                    Text("\(percent)%").monospacedDigit()
                    Button(text("Cancel", "Отменить")) { transfer.cancel() }
                }
                ProgressView(value: Double(percent), total: 100).tint(.orange)
            } else if let release = transfer.release {
                Button {
                    transfer.offer?(release)
                } label: {
                    Label(transfer.archive == nil ? text("Update to ", "Обновить до ") + release.version :
                          text("Install update…", "Установить обновление…"),
                          systemImage: transfer.archive == nil ? "arrow.down.circle" : "checkmark.seal")
                }.tint(.orange)
            }
            if alwaysVisible && transfer.percent == nil {
                Button(transfer.checking ? text("Checking…", "Проверка…") :
                       text("Check for updates", "Проверить обновления")) { transfer.check() }
                    .disabled(transfer.checking)
            }
            if !transfer.message.isEmpty && (alwaysVisible || transfer.release != nil) {
                Text(transfer.message).foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless).font(.callout)
    }
}

struct AboutZUN: View {
    @AppStorage("disableReleaseChecks") private var disabled = false
    @ObservedObject private var transfer = UpdateTransfer.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: Bundle.main.infoDictionary?["CFBundleGetInfoString"] as? String ?? "ZUN")
                        .font(.title2.bold())
                    Text(text("Local AI for Apple Silicon", "Локальный ИИ для Apple Silicon")).foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: Binding(get: { !disabled }, set: {
                    disabled = !$0
                    transfer.preferencesChanged?()
                })) {
                    Label(text("Daily update check", "Ежедневная проверка обновлений"), systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small).tint(.orange)
                if let lastCheck = transfer.lastCheck {
                    Text(text("Last checked: ", "Последняя проверка: ") +
                         lastCheck.formatted(date: .abbreviated, time: .shortened) +
                         (transfer.source.map { " · " + $0.rawValue } ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                UpdateRow(alwaysVisible: true)
            }.padding(14).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
            Text(text("Choose an update in the fox menu. ZUN verifies it and restarts. Models stay in place.",
                      "Выберите обновление в меню лисёнка. ZUN проверит его и перезапустится. Модели останутся на месте."))
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            Link(text("Website", "Сайт"), destination: URL(string:"https://zun.neshtat.ru/")!)
            Link(text("Source & documentation", "Исходники и документация"), destination: URL(string:"https://github.com/NESHTAT/zun")!)
            Link(text("Releases", "Релизы"), destination: URL(string:"https://github.com/NESHTAT/zun/releases")!)
            Link(text("Report a problem", "Сообщить о проблеме"), destination: URL(string:"https://github.com/NESHTAT/zun/issues/new")!)
        }.padding(18).frame(maxWidth:.infinity,alignment:.leading)
            .background(.primary.opacity(0.048), in: RoundedRectangle(cornerRadius: 14))
    }
}
