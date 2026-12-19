use zun_core::qwen4::delta::{INPUT, OUTPUT, Parameters, State};

fn fixture(count: usize, seed: usize) -> Vec<f32> {
    (0..count)
        .map(|i| ((i * 13 + i / 11 * 7 + seed * 31) % 127) as f32 / 64. - 63. / 64.)
        .collect()
}

#[test]
#[ignore = "requires a cool Apple Silicon Mac with Metal; synthetic data only"]
fn five_steps_match_cpu_and_preserve_history() {
    let run = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/InferenceGuard.swift"),
                "\n",
                include_str!("../src/PipelineCache.swift"),
                "\n",
                include_str!("../src/Qwen4Delta.swift"),
                "\n",
                include_str!("qwen4_delta.swift")
            ),
        ])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    let (words, tail) = run.stdout.as_chunks::<4>();
    assert!(tail.is_empty());
    let mut gpu = words.iter().map(|&word| f32::from_le_bytes(word));
    let mut compare = |label: &str, values: &[f32], tolerance: f32| {
        let mut max_error = 0f32;
        for (i, &expected) in values.iter().enumerate() {
            let actual = gpu.next().expect("truncated Metal result");
            let error = (actual - expected).abs();
            assert!(error <= tolerance, "{label}[{i}] CPU={expected} Metal={actual}");
            max_error = max_error.max(error);
        }
        println!("{label}: {} values, max error {max_error}", values.len());
    };
    let parameters = Parameters {
        filter: &fixture(32768, 1),
        log_rate: &fixture(32, 2),
        time_bias: &fixture(32, 3),
        scale: &fixture(128, 4),
    };
    let mut state = State::default();
    let mut out = vec![0.; OUTPUT];
    for seed in 5..=9 {
        state.step(&fixture(INPUT, seed), &parameters, &mut out).unwrap();
        compare("output", &out, 2e-5);
    }
    let (matrix, history) = state.buffers();
    compare("matrix", matrix, 2e-6);
    compare("history", history, 0.);
    assert_eq!(gpu.next(), None);
}
