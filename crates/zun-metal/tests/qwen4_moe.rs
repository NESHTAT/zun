#[test]
#[ignore = "requires explicit Metal test approval; synthetic data only"]
fn routed_and_shared_experts_match_sparse_input() {
    let run = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/InferenceGuard.swift"),
                "\n",
                include_str!("../src/PipelineCache.swift"),
                "\n",
                include_str!("../src/Qwen4Experts.swift"),
                "\n",
                include_str!("qwen4_moe.swift")
            ),
        ])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    assert_eq!(run.stdout.len(), 8192);
    let rows = run.stdout.as_chunks::<4>().0;
    assert!(rows.iter().all(|&b| f32::from_le_bytes(b).is_finite()));
    // Independent f64 dot products for x[64]=-1/4, x[2047]=1.
    for (row, want) in [
        (0, 81.37765579170214),
        (1, 68.48592766169097),
        (1023, 73.08786974048142),
        (2047, 76.19665986175167),
    ] {
        let value = f64::from(f32::from_le_bytes(rows[row]));
        assert!((value - want).abs() < 0.0001, "row {row}: {value} vs {want}");
    }
}
