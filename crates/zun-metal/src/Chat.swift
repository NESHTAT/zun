import Foundation
import Metal

func chat() throws -> [String: Any] {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let request = try JSONDecoder().decode(Request.self, from: data)
    guard let path = ProcessInfo.processInfo.environment["ZUN_INKLING_FILE"]
    else { throw CheckError.invalidDispatch }
    if !request.check { try InferenceGuard.memory() }
    let cases = try Checkpoint(request, path: path).prepare()
    if request.check {
        var result: [String: Any] = ["visits": cases.count, "tensors": request.tensors.count]
        do {
            try InferenceGuard.memory()
            result["memory"] = "ok"
        } catch {
            result["memory"] = String(describing: error)
        }
        return result
    }
    let monitor = try InferenceGuard()
    guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory,
          let queue = device.makeCommandQueue() else { throw CheckError.noDevice }
    guard UInt64(request.file.length) + (3 << 30) <= device.recommendedMaxWorkingSetSize
    else { throw InferenceGuard.Failure.memory }
    try monitor.start()
    let library = PipelineCache(try device.makeLibrary(source: request.source, options: nil))
    let result = try inklingPrefix(cases, library: library, queue: queue,
                                   diagnostics: false, guardStep: monitor.step)
    try InferenceGuard.memory()
    guard result.count == 1, (1...request.limit).contains(result[0].count)
    else { throw CheckError.execution }
    return ["ids": result[0].map { Int($0) }]
}

do {
    let response = try chat()
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: response))
} catch let reason as InferenceGuard.Failure {
    FileHandle.standardOutput.write(Data("{\"guard\":\"\(reason)\"}".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data("ZUN Metal: \(error)\n".utf8))
    exit(1)
}
