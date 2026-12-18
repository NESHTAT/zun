#[test]
#[ignore = "requires Apple Silicon Metal and cool, idle hardware; no model required"]
fn sliced_int4_matches_independent_dispatches() {
    let status = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/InferenceGuard.swift"),
                "\n",
                include_str!("../src/MappedWeights.swift"),
                "\n",
                include_str!("../src/PipelineCache.swift"),
                "\n",
                include_str!("../src/VisitScratch.swift"),
                "\n",
                include_str!("../src/Int8Projection.swift"),
                "\n",
                include_str!("../src/SelectedExperts.swift"),
                "\n",
                include_str!("affine.swift")
            ),
        ])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .status()
        .unwrap();
    assert!(status.success());
}
