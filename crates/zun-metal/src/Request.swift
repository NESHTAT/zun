import Foundation
import Metal

enum CheckError: Error { case noDevice, allocation, invalidDispatch, execution }

extension Request {
    struct Router: Decodable {
        let experts: SelectedExperts.Layer?
        let file: MappedWeights.Identity
        let matrix: Int
        let bias: Int
        let signs: Int?
    }
    struct Projection: Decodable {
        let file: MappedWeights.Identity
        let rows: Int
        let packed: Int
        let scales: Int
        let global: Int?
        let signs: Int?
        let outputSigns: Int?
    }
    struct Block: Decodable {
        let stack: Int
        let stride: Int
        let position: UInt32
        let step: MetalKV.Step
        let keyFilter: [Float]?
        let valueFilter: [Float]?
        let profiles: [Float]?
    }
}
