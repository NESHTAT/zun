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
    func verifyArchive(_ file: URL) throws {
        guard let asset = assets.first(where: { $0.name == filename && $0.state == "uploaded" }),
              let size = asset.size, size > 0, size <= 512 * 1024 * 1024,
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
    private var download: URLSessionDownloadTask?
    private var generation = UUID()
    var offer: ((StudioUpdate) -> Void)?

    func check() {
        guard !checking, percent == nil,
              let info = Bundle.main.infoDictionary?["CFBundleGetInfoString"] as? String,
              let tag = StudioUpdate.currentTag(info) else { return }
        checking = true
        message = ""
        Task {
            defer { checking = false }
            do {
                if let latest = try StudioUpdate.newest(try await StudioUpdate.fetch(), current: tag, skipped: nil) {
                    offer?(latest)
                } else { message = text("Up to date", "Установлена последняя версия") }
            } catch { message = text("Could not check for updates", "Не удалось проверить обновления") }
        }
    }

    func cancel() {
        generation = UUID()
        download?.cancel()
        download = nil
        percent = nil
    }

    func start(_ item: StudioUpdate) {
        guard percent == nil, let url = item.download else { return }
        release = item
        archive = nil
        message = ""
        guard let asset = item.assets.first(where: { $0.name == item.filename && $0.state == "uploaded" }),
              let size = asset.size, size > 0, size <= 512 * 1024 * 1024,
              asset.digest?.hasPrefix("sha256:") == true else {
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
                    self.percent = nil
                    self.download = nil
                    NSWorkspace.shared.activateFileViewerSelecting([zip])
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
            } else if let file = transfer.archive {
                Button(text("Verified ZIP · Show in Finder", "ZIP проверен · Показать в Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
            } else if let release = transfer.release {
                Button(text("Download", "Скачать") + " ZUN " + release.version) { transfer.start(release) }
            } else if alwaysVisible {
                Button(text("Check for updates", "Проверить обновления")) { transfer.check() }
                    .disabled(transfer.checking)
            }
            if !transfer.message.isEmpty && (alwaysVisible || transfer.release != nil) {
                Text(transfer.message).foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless).font(.callout)
    }
}

struct AboutZUN: View {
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
            UpdateRow(alwaysVisible: true)
            Text(text("Downloads a ZIP from GitHub and checks its SHA-256. Install manually from Finder.",
                      "ZUN скачает ZIP с GitHub и проверит SHA-256. Установка вручную из Finder."))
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
