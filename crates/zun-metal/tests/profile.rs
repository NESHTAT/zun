#[test]
#[ignore = "requires Swift; synthetic host clock and command buffers, no GPU"]
fn profile_handles_deferred_commands_and_clock_errors() {
    let source = include_str!("../src/MetalProfile.swift").replace("import Metal", "");
    let status = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            &format!("{source}\n{}", include_str!("profile.swift")),
        ])
        .status()
        .unwrap();
    assert!(status.success());
}
