import Foundation

struct ModelImport: Identifiable {
    let id = UUID()
    let url: URL
    let gguf: GGUFModel?
    let inspection: Inspection?
    let format: String
    let size: Int64
    var neutrino: NeutrinoBundle.Draft?

    static func inspect(_ input: URL) async throws -> Self {
        let invalid = InklingSource.Failure.integrity
        guard input.isFileURL, input.host == nil || input.host == "" || input.host == "localhost" else { throw invalid }
        let url = input.standardizedFileURL
        let name = url.lastPathComponent
        guard url.pathComponents.count > 2, !url.pathComponents.contains(where: { $0.hasPrefix(".") }),
              url.resolvingSymlinksInPath().path == url.path else { throw invalid }
        let meta = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard meta.isSymbolicLink == false else { throw invalid }
        if meta.isDirectory == true {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(NeutrinoBundle.weights.name).path) {
                let draft = try NeutrinoBundle.mac.inspect(url)
                let size = NeutrinoBundle.weights.size + (draft == .verified ? NeutrinoBundle.accelerator.size : 0)
                return Self(url: url, gguf: nil, inspection: nil, format: "Neutrino-2 · Mac", size: size, neutrino: draft)
            }
            let cli = ModelCLI(directory: url.deletingLastPathComponent())
            let info = try await cli.inspect(name)
            guard info.weights.fileBytes > 0, info.weights.tensors > 0 else { throw invalid }
            let format: String
            if Mirai.names.contains(name) {
                try Mirai.validate(url)
                format = "Qwen4 · Metal"
            } else if let shards = info.weights.shards, shards > 0 {
                format = "Safetensors · MLX"
            } else if name == MetalProfile.names.first || name == InklingSource.folder {
                format = "ZUN · Metal"
            } else { throw invalid }
            return Self(url: url, gguf: nil, inspection: info, format: format, size: info.weights.fileBytes)
        }
        let model = try GGUFModel.inspect(url)
        try model.validate()
        try GGUFDirectory.check(model)
        return Self(url: url, gguf: model, inspection: nil, format: "GGUF", size: model.size)
    }
}

// Bound parsing to the directory, never map or execute tensor data.
private struct GGUFDirectory {
    let bytes: UnsafeRawBufferPointer
    var cursor = 8
    private static let invalid = InklingSource.Failure.integrity

    static func check(_ model: GGUFModel) throws {
        let handle = try FileHandle(forReadingFrom: model.file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 32 << 20) else { throw invalid }
        try data.withUnsafeBytes { bytes in
            var reader = Self(bytes: bytes)
            try reader.validate(size: Int(model.size))
        }
    }

    mutating func skip(_ n: Int) throws {
        guard n >= 0, n <= bytes.count - cursor else { throw Self.invalid }
        cursor += n
    }

    mutating func number(_ width: Int, limit: Int = Int.max) throws -> Int {
        let start = cursor
        try skip(width)
        let raw = width == 4 ? UInt64(bytes.loadUnaligned(fromByteOffset: start, as: UInt32.self).littleEndian)
                             : bytes.loadUnaligned(fromByteOffset: start, as: UInt64.self).littleEndian
        guard raw <= UInt64(limit) else { throw Self.invalid }
        return Int(raw)
    }

    mutating func name() throws -> String {
        let n = try number(8, limit: 4096)
        guard n > 0 else { throw Self.invalid }
        let start = cursor
        try skip(n)
        let raw = bytes[start..<cursor]
        guard !raw.contains(0), let value = String(bytes: raw, encoding: .utf8)
        else { throw Self.invalid }
        return value
    }

    mutating func skipValues(_ type: Int, count: Int) throws {
        let widths = [1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8]
        if type == 8 {
            for _ in 0..<count { try skip(number(8, limit: bytes.count)) }
        } else {
            guard type < widths.count, widths[type] > 0 else { throw Self.invalid }
            try skip(count * widths[type])
        }
    }

    // GGML type -> (elements per block, encoded bytes per block).
    static let blocks: [Int: (Int, Int)] = [
        0: (1, 4), 1: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22), 7: (32, 24),
        8: (32, 34), 9: (32, 36), 10: (256, 84), 11: (256, 110), 12: (256, 144),
        13: (256, 176), 14: (256, 210), 15: (256, 292), 16: (256, 66), 17: (256, 74),
        18: (256, 98), 19: (256, 50), 20: (32, 18), 21: (256, 110), 22: (256, 82),
        23: (256, 136), 24: (1, 1), 25: (1, 2), 26: (1, 4), 27: (1, 8), 28: (1, 8),
        29: (256, 56), 30: (1, 2), 34: (256, 54), 35: (256, 66), 39: (32, 17)
    ]

    mutating func validate(size: Int) throws {
        let tensors = try number(8, limit: 100_000)
        let fields = try number(8, limit: 100_000)
        var alignment = 32
        var keys = Set<String>()
        for _ in 0..<fields {
            let key = try name()
            guard keys.insert(key).inserted else { throw Self.invalid }
            let type = try number(4)
            if key == "general.alignment" {
                guard type == 4 else { throw Self.invalid }
                alignment = try number(4, limit: 65536)
                guard alignment.nonzeroBitCount == 1 else { throw Self.invalid }
            } else if key == "split.count" {
                guard type == 2 else { throw Self.invalid }
                try skip(2)
                guard bytes[cursor - 2] == 1, bytes[cursor - 1] == 0 else { throw Self.invalid }
            } else if key == "general.architecture" {
                guard type == 8 else { throw Self.invalid }
                _ = try name()
            } else if type == 9 {
                let element = try number(4)
                let count = try number(8, limit: 4_000_000)
                try skipValues(element, count: count)
            } else { try skipValues(type, count: 1) }
        }
        guard keys.contains("general.architecture"), tensors > 0 else { throw Self.invalid }
        var ranges: [Range<Int>] = []
        var names = Set<String>()
        for _ in 0..<tensors {
            guard names.insert(try name()).inserted else { throw Self.invalid }
            let rank = try number(4, limit: 4)
            guard rank > 0 else { throw Self.invalid }
            let first = try number(8, limit: size)
            var rows = 1
            for _ in 1..<rank {
                let n = try number(8, limit: size)
                guard n > 0, rows <= size / n else { throw Self.invalid }
                rows *= n
            }
            guard let (block, stride) = Self.blocks[try number(4)], first > 0, first % block == 0 else { throw Self.invalid }
            let offset = try number(8, limit: size)
            let row = first / block * stride
            guard offset % alignment == 0, rows <= (size - offset) / row else { throw Self.invalid }
            ranges.append(offset..<(offset + rows * row))
        }
        let start = (cursor + alignment - 1) / alignment * alignment
        var end = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound >= end, range.upperBound <= size - start else { throw Self.invalid }
            end = range.upperBound
        }
    }
}
