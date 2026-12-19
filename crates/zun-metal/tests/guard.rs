#[test]
#[ignore = "requires macOS Swift tools; no sensors or model required"]
fn cooldown_requires_uninterrupted_safe_samples() {
    let status = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/InferenceGuard.swift"),
                r#"
                var elapsed = 0
                let samples: [Float] = [50, 51, 52, 53, 55, 54, 53, 52, 51, 50]
                try InferenceGuard.awaitCool(read: { samples[elapsed] }, wait: { elapsed += 1 })
                precondition(elapsed == 9)

                func check(_ expected: InferenceGuard.Failure, seconds: Int, read: () throws -> Float) {
                    var ticks = 0
                    do {
                        try InferenceGuard.awaitCool(read: read, wait: { ticks += 1 })
                        fatalError("unsafe start")
                    } catch let reason as InferenceGuard.Failure {
                        precondition(reason == expected && ticks == seconds)
                    } catch { fatalError("unexpected failure") }
                }
                check(.cooldown, seconds: 60) { 55 }
                check(.temperature, seconds: 0) { 80 }
                check(.swap, seconds: 0) { throw InferenceGuard.Failure.swap }
                check(.pressure, seconds: 0) { throw InferenceGuard.Failure.pressure }
                check(.sensors, seconds: 0) { throw InferenceGuard.Failure.sensors }
                let strict = InferenceGuard.MemoryGate()
                try strict.observe(used: 0, pressure: 1)
                do { try strict.observe(used: 1, pressure: 1); fatalError() }
                catch InferenceGuard.Failure.swap {}
                let gate = InferenceGuard.MemoryGate(stableSwap: true)
                do { try gate.observe(used: (512 << 20) + 1, pressure: 1); fatalError() }
                catch InferenceGuard.Failure.swapLimit {}
                try gate.observe(used: 512 << 20, pressure: 1)
                var seconds = 0
                try InferenceGuard.awaitCool(read: {
                    try gate.observe(used: seconds < 4 ? 512 << 20 : 100, pressure: 1)
                    return 45
                }, wait: { seconds += 1 }, swap: { gate.previous })
                precondition(seconds == 8)
                do { try gate.observe(used: 101, pressure: 1); fatalError() }
                catch InferenceGuard.Failure.swapGrowth {}
                do { try gate.observe(used: 100, pressure: 2); fatalError() }
                catch InferenceGuard.Failure.pressure {}
                let base = ContinuousClock.now
                var window = InferenceGuard.IdleWindow()
                func record(_ ms: Int, _ temp: Float = 50, _ used: UInt64 = 10) throws -> Bool {
                    try window.record(temp, used: used, now: base + .milliseconds(ms))
                }
                for i in 0...20 {
                    let ready = try record(i * 200)
                    precondition(ready == (i == 20))
                }
                let warm = try record(4100, 55)
                let fresh = try record(4200)
                precondition(!warm && !fresh)
                for i in 1...20 { _ = try record(4200 + i * 200) }
                let stale = try record(9000)
                precondition(!stale)
                for i in 1...20 { _ = try record(9000 + i * 200) }
                let changed = try record(13100, 50, 9)
                precondition(!changed)
                do { _ = try record(13200, 80); fatalError() }
                catch InferenceGuard.Failure.temperature {}

                typealias Pace = InferenceGuard.Pacing
                var clock: UInt64 = 0
                func drive(_ pace: Pace, _ temperatures: [Float],
                           failure: InferenceGuard.Failure = .sensors) throws {
                    var values = temperatures.makeIterator()
                    try pace.step(read: {
                        guard let t = values.next() else { throw failure }
                        return t
                    }, now: { clock }, sleep: { clock += $0 * 1_000_000 })
                    precondition(values.next() == nil)
                }
                let paced = Pace()
                try drive(paced, [59])
                try drive(paced, [])
                precondition(paced.pauses == 0)
                clock += 25_000_000
                try drive(paced, [60, 61])
                clock += 20_000_000
                try drive(paced, [65, 66])
                precondition(paced.holds == 0 && paced.pauseNanos == 14_000_000)
                clock += 10_000_000
                try drive(paced, [70, 63, 64, 62, 61])
                precondition(paced.holds == 1 && paced.peak == 70 && paced.pauseNanos == 114_000_000)
                clock += 20_000_000
                try drive(paced, [66, 63, 63])
                precondition(paced.holds == 2 && paced.pauses == 8)
                let surge = Pace()
                try drive(surge, [60, 68, 61, 62])
                precondition(surge.holds == 1 && surge.pauseNanos == 54_000_000)
                for sequence: [Float] in [[80], [65, 80], [72, 63, 80]] {
                    do { try drive(Pace(), sequence); fatalError() }
                    catch InferenceGuard.Failure.temperature {}
                }
                for reason: InferenceGuard.Failure in [.pressure, .swapGrowth, .sensors, .swapSensor] {
                    do { try drive(Pace(), [72], failure: reason); fatalError() }
                    catch let actual as InferenceGuard.Failure { precondition(actual == reason) }
                }
                let hot = Pace()
                do { try drive(hot, Array(repeating: 72, count: 401)); fatalError() }
                catch InferenceGuard.Failure.thermalTimeout {}
                precondition(hot.pauseNanos == 10_000_000_000)
                "#
            ),
        ])
        .status()
        .unwrap();
    assert!(status.success());
}
