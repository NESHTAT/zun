import AppKit
import CryptoKit
import Darwin

struct Install: Sendable {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    struct Version: Equatable {
        let tag: String
        let build: Int
        let inode: ino_t
    }

    let home: URL
    let systemApp: URL
    let archive: URL
    let running: @Sendable () -> Bool
    enum Step: Sendable { case extract, signature, backup, checkBackup, finalSignature }
    var timeout: @Sendable (Step) -> DispatchTimeInterval = { step in
        switch step {
        case .signature, .finalSignature: .seconds(30)
        case .extract, .backup, .checkBackup: .seconds(60)
        }
    }
    var folder: URL { home.appendingPathComponent("Applications") }
    var app: URL { folder.appendingPathComponent("ZUN.app") }
    private var fs: FileManager { .default }

    static var current: Install {
        Install(home: FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath(),
                systemApp: URL(fileURLWithPath: "/Applications/ZUN.app"),
                archive: Bundle.main.resourceURL!.appendingPathComponent("ZUN.zip"),
                running: { !NSRunningApplication.runningApplications(withBundleIdentifier: "ru.neshtat.zun.studio").isEmpty })
    }

    private func tool(_ step: Step, _ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + timeout(step)
        try process.run()
        guard exited.wait(timeout: deadline) == .success, DispatchTime.now() < deadline else {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .seconds(2))
            }
            throw Failure("Время ожидания истекло. Повторите попытку.")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw Failure("Не удалось проверить или скопировать приложение. Проверьте свободное место и образ.")
        }
    }

    private func version(_ url: URL) throws -> Version? {
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 && errno == ENOENT { return nil }
        guard metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_uid == geteuid(),
              url.resolvingSymlinksInPath().path == url.path,
              let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
              plist["CFBundleIdentifier"] as? String == "ru.neshtat.zun.studio",
              plist["CFBundleExecutable"] as? String == "ZunStudio",
              let label = plist["CFBundleGetInfoString"] as? String,
              let tag = StudioUpdate.currentTag(label),
              let value = plist["CFBundleVersion"] as? String, let build = Int(value), build > 0 else {
            throw Failure("В месте установки найден другой объект. Замена отменена.")
        }
        return Version(tag: tag, build: build, inode: metadata.st_ino)
    }

    func inspect() throws -> Version? {
        guard !fs.fileExists(atPath: systemApp.path) else {
            throw Failure("ZUN уже есть в общих «Программах». Обновите его из меню приложения.")
        }
        guard folder.resolvingSymlinksInPath().path == folder.path else {
            throw Failure("Папка «Программы» перенаправлена. Установка остановлена.")
        }
        let prior = try version(app)
        if let prior {
            guard let rank = StudioUpdate.key(prior.tag), let target = StudioUpdate.key(Payload.tag),
                  rank.lexicographicallyPrecedes(target) || (rank == target && prior.build <= Payload.build) else {
                throw Failure("Уже установлена более новая версия ZUN.")
            }
        }
        return prior
    }

    func verifyInstalled() throws {
        guard let installed = try inspect(), installed.tag == Payload.tag, installed.build == Payload.build else {
            throw Failure("Не удалось найти установленную сборку ZUN.")
        }
        try tool(.signature, "/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    func install(expected: Version?, report: (Double, String) -> Void) throws {
        func check() throws {
            guard !running() else { throw Failure("Завершите ZUN через меню лисёнка и повторите попытку.") }
            guard try inspect() == expected else { throw Failure("Состав приложений изменился. Откройте установщик заново.") }
        }
        try check()
        if expected?.tag == Payload.tag && expected?.build == Payload.build {
            throw Failure("Эта сборка уже установлена.")
        }
        report(0.08, "Проверка образа")
        let data = try Data(contentsOf: archive)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == Payload.sha else {
            throw Failure("Архив повреждён. Получите новый образ ZUN.")
        }
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        let stage = folder.appendingPathComponent(".zun-\(UUID()).noindex")
        try fs.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepStage = false
        defer { if !keepStage { try? fs.removeItem(at: stage) } }
        let zip = stage.appendingPathComponent("payload.zip")
        try data.write(to: zip, options: .withoutOverwriting)
        report(0.25, "Распаковка ZUN")
        try tool(.extract, "/usr/bin/ditto", ["-x", "-k", zip.path, stage.path])
        let next = stage.appendingPathComponent("ZUN.app")
        report(0.52, "Проверка подписи")
        guard let candidate = try version(next), candidate.tag == Payload.tag, candidate.build == Payload.build else {
            throw Failure("Версия приложения не соответствует образу.")
        }
        try tool(.signature, "/usr/bin/codesign", ["--verify", "--deep", "--strict", next.path])
        if let expected {
            report(0.66, "Сохранение предыдущей версии")
            try tool(.signature, "/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            let backups = home.appendingPathComponent("Library/Application Support/ZUN/Retired-interfaces.noindex")
            try fs.createDirectory(at: backups, withIntermediateDirectories: true)
            let backup = backups.appendingPathComponent("ZUN-\(expected.tag)-\(expected.build)-\(UUID()).zip")
            let partial = backups.appendingPathComponent(".\(UUID()).partial")
            defer { try? fs.removeItem(at: partial) }
            try tool(.backup, "/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, partial.path])
            try tool(.checkBackup, "/usr/bin/unzip", ["-tq", partial.path])
            try fs.moveItem(at: partial, to: backup)
        }
        report(0.9, "Установка ZUN")
        try check()
        guard try version(next) == candidate,
              renamex_np(next.path, app.path, UInt32(expected == nil ? RENAME_EXCL : RENAME_SWAP)) == 0 else {
            throw Failure("Не удалось разместить ZUN в папке «Программы».")
        }
        keepStage = true
        do {
            guard try version(app) == candidate, try version(next) == expected else {
                throw Failure("Папка изменилась во время установки.")
            }
            try tool(.finalSignature, "/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        } catch {
            if (try? version(app)) == candidate, (try? version(next)) == expected,
               renamex_np(app.path, next.path, UInt32(expected == nil ? RENAME_EXCL : RENAME_SWAP)) == 0 {
                keepStage = false
                throw error
            }
            throw Failure("Проверьте папку «Программы». Временная копия сохранена: \(stage.lastPathComponent)")
        }
        keepStage = false
        report(1, "Готово")
    }
}
