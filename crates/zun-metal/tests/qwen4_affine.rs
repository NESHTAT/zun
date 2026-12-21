const CASES: [(usize, usize, usize, usize); 4] = [
    (4, 64, 512, 16),
    (6, 64, 2048, 5),
    (8, 64, 192, 1),
    (8, 128, 512, 3),
];

// Independent bit-at-a-time reference, including codes that straddle byte boundaries.
fn reference(bits: usize, group: usize, width: usize, positions: usize) -> Vec<f32> {
    let mut result = vec![-123.; 4];
    for pos in 0..positions {
        for row in 0..7 {
            let mut sum = 0f64;
            for col in 0..width {
                let at = row * width + col;
                let mut code = 0u32;
                for bit in 0..bits {
                    let index = at * bits + bit;
                    let offset = index / 8;
                    let byte = (offset * 37 + offset / 11 + 13) as u8;
                    code |= u32::from((byte >> (index % 8)) & 1) << bit;
                }
                let scale = if (at / group).is_multiple_of(3) {
                    -1. / 128.
                } else {
                    1. / 64.
                };
                let bias = if (at / group).is_multiple_of(2) {
                    -0.5
                } else {
                    0.25
                };
                let i = pos * width + col;
                let x = ((i * 7 + i / 13) % 31) as f64 - 15.;
                sum += (f64::from(code) * scale + bias) * x / 32.;
            }
            result.push(sum as f32);
        }
    }
    result.extend([-123.; 4]);
    result
}

#[test]
#[ignore = "requires explicit Metal test approval; synthetic data only"]
fn packed_affine_projections_match_cpu() {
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
                include_str!("../src/Qwen4Affine.swift"),
                "\n",
                include_str!("qwen4_affine.swift")
            ),
        ])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    let (words, tail) = run.stdout.as_chunks::<4>();
    assert!(tail.is_empty());
    let mut actual = words.iter().map(|&word| f32::from_le_bytes(word));
    for (bits, group, width, positions) in CASES {
        for (i, expected) in reference(bits, group, width, positions).into_iter().enumerate() {
            let value = actual.next().expect("truncated Metal output");
            // Dyadic fixture values and short rows keep all partial sums exact.
            assert_eq!(value, expected, "INT{bits} group {group} output {i}");
        }
    }
    assert_eq!(actual.next(), None);
}
