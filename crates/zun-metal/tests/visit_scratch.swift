guard let device = MTLCreateSystemDefaultDevice() else { fatalError("Metal unavailable") }
let pool = VisitScratch(device)
let rows = try (0..<32).map { _ in try pool.take(9216) }
let rotated = try pool.take(9216, privateStorage: true)
let heads = try pool.take(20480)
precondition(Set((rows + [rotated, heads]).map { ObjectIdentifier($0) }).count == 34)
precondition(rotated.storageMode == .private && heads.length == 20480)
precondition(rows.allSatisfy { $0.storageMode == .shared && $0.hazardTrackingMode == .tracked })
for count in [1, 16, 32] {
    pool.beginVisit()
    let first = try pool.take(20480)
    let second = try pool.take(9216, privateStorage: true)
    precondition(first === heads && second === rotated)
    for row in rows.prefix(count) {
        let next = try pool.take(9216)
        precondition(next === row)
    }
}
precondition(pool.allocations == 34 && pool.hits == 55 && pool.bytes == 33 * 9216 + 20480)
do {
    _ = try pool.take(1 << 20)
    fatalError("scratch budget exceeded")
} catch VisitScratch.Failure.budget {}
print("Visit scratch: isolation, storage, reuse and budget OK")
