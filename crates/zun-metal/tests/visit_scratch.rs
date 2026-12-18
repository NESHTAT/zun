#[test]
#[ignore = "requires a Metal device; allocates buffers without submitting GPU commands"]
fn visit_scratch_isolated_until_reset() {
    let status = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/VisitScratch.swift"),
                "\n",
                include_str!("visit_scratch.swift")
            ),
        ])
        .status()
        .unwrap();
    assert!(status.success());
}
