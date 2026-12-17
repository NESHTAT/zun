import Metal

/// One library per serial encoding session. Kernels use no function constants.
final class PipelineCache {
    enum Failure: Error { case missingKernel(String) }
    private let source: MTLLibrary
    private var states: [String: MTLComputePipelineState] = [:]
    private(set) var hits = 0
    var count: Int { states.count }

    init(_ source: MTLLibrary) { self.source = source }

    func pipeline(_ name: String) throws -> MTLComputePipelineState {
        if let state = states[name] {
            hits += 1
            return state
        }
        guard let fn = source.makeFunction(name: name) else { throw Failure.missingKernel(name) }
        let state = try source.device.makeComputePipelineState(function: fn)
        states[name] = state
        return state
    }
}
