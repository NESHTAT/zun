import Foundation
import Darwin

// Mac data only. Verification never loads Fermion libraries or evaluates the template.
struct NeutrinoBundle {
    typealias Asset = InklingSource.Asset
    static let baseRevision = "1c3d929300a9c4629a469b33ca6c247f81939990" // FermionResearch/Neutrino-2
    static let draftRevision = "bb1409883069258c9da17ad459ef881312be34a0" // FermionResearch/Neutrino-2-Draft
    static let weights = Asset(name: "neutrino-2-mac.weights", size: 4_841_920_896,
        hash: "08112f22b4d24b6e71f2ea0b5f7dc01f086deab90045c36d524f78ea3a92e1e2")
    static let accelerator = Asset(name: "neutrino-2-draft-mac-v4.weights", size: 137_539_456,
        hash: "3e9c7f4fd60bd39d76e811ddfdb32371c8b693ee0a0947aad8f2c3b00f40ac69")
    private static let notices = [
        Asset(name: "LICENSE.md", size: 6559, hash: "4262eb40b8a9ffd4d1fd6eb8eb60d029e65e7e130e3f2b60986e942373932537"),
        Asset(name: "LICENSE-APACHE-2.0.txt", size: 11358, hash: "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
        Asset(name: "NOTICE", size: 528, hash: "d22bfee11cb6a945aec719c6ef8949c63fb5830d69576d76a960c309527f902a")
    ]
    static let mac = Self(base: notices + [
        Asset(name: "config.json", size: 189, hash: "8bc6694442fbda6f4e33da961aee5f016512979fdf49b50b85d3cec38770ec49"),
        Asset(name: "chat_template.jinja", size: 9861, hash: "49a498565f6e2b8c8a168380b581dbbc65aac52d18413abaa33942b887374dc6"),
        Asset(name: "tokenizer.json", size: 26_178_678, hash: "7f332727f9a3f093dd452a39cc978e6757627e5dad1b0673aa4e75174f236dd6"),
        weights
    ], draft: (notices + [
        Asset(name: "config.json", size: 114, hash: "d9d58dd6a5faad1aed221847a3a116c5be50c3d99bcdcf01ca4a9ea032f40b1a")
    ]).map { Asset(name: "draft/" + $0.name, size: $0.size, hash: $0.hash) } + [accelerator])

    let base: [Asset]
    let draft: [Asset]
    enum Draft { case absent, verified, invalid }

    // Detect changes across checksum verification and cooldown without hashing weights twice.
    struct LaunchFiles: Sendable {
        private struct Stamp: Equatable, Sendable {
            let device: dev_t
            let inode: ino_t
            let size: off_t
            let changedSeconds, changedNanos, modifiedSeconds, modifiedNanos: Int

            init(_ url: URL) throws {
                var info = stat()
                guard url.resolvingSymlinksInPath().path == url.path,
                      lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG
                else { throw InklingSource.Failure.integrity }
                device = info.st_dev
                inode = info.st_ino
                size = info.st_size
                changedSeconds = info.st_ctimespec.tv_sec
                changedNanos = info.st_ctimespec.tv_nsec
                modifiedSeconds = info.st_mtimespec.tv_sec
                modifiedNanos = info.st_mtimespec.tv_nsec
            }
        }

        private let files: [URL: Stamp]

        init(bundle: NeutrinoBundle, folder: URL, draft: Bool, helper: URL) throws {
            let assets = bundle.base + (draft ? bundle.draft : [])
            var files = [helper: try Stamp(helper)]
            for asset in assets {
                try Task.checkCancellation()
                let url = folder.appendingPathComponent(asset.name)
                files[url] = try Stamp(url)
            }
            self.files = files
        }

        func check() throws {
            for (url, stamp) in files {
                guard try Stamp(url) == stamp else { throw InklingSource.Failure.integrity }
            }
        }
    }

    func inspect(_ folder: URL) throws -> Draft {
        func verify(_ assets: [Asset]) throws {
            for asset in assets {
                try Task.checkCancellation()
                let file = folder.appendingPathComponent(asset.name)
                guard file.resolvingSymlinksInPath().path == file.path,
                      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                else { throw InklingSource.Failure.integrity }
                try asset.verify(file)
            }
        }
        try verify(base)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard names.contains(Self.accelerator.name) else { return .absent }
        do {
            try verify(draft)
            return .verified
        } catch {
            try Task.checkCancellation()
            return .invalid
        }
    }
}
