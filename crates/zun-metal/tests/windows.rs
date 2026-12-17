#[test]
#[ignore = "requires a unified-memory Metal device; no model required"]
fn shared_weight_windows() {
    let status = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/MappedWeights.swift"),
                "\n",
                include_str!("windows.swift")
            ),
        ])
        .status()
        .unwrap();
    assert!(status.success());
}
