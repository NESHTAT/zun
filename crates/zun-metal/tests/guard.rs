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
                "#
            ),
        ])
        .status()
        .unwrap();
    assert!(status.success());
}
