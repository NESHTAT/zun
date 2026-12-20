use zun_core::backend::cpu::q4k_gemv;

#[test]
#[ignore = "requires explicit Metal approval and independent watchdog; synthetic only"]
fn q4k_projections_match_cpu() {
    let run = std::process::Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../src/InferenceGuard.swift"),
                "\n",
                include_str!("../src/PipelineCache.swift"),
                "\n",
                include_str!("../src/Q4K.swift"),
                "\n",
                include_str!("q4k.swift")
            ),
        ])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    let (words, tail) = run.stdout.as_chunks::<4>();
    assert!(tail.is_empty());
    let mut actual = words.iter().map(|&word| f32::from_le_bytes(word));
    for (width, positions) in [(256, 16), (4096, 3), (6656, 5), (19968, 1)] {
        let rows = 7;
        let mut matrix: Vec<u8> = (0..rows * (width / 256) * 144)
            .map(|i| (i * 37 + i / 11 + 13) as u8)
            .collect();
        for b in matrix.as_chunks_mut::<144>().0 {
            b[..4].copy_from_slice(&[0, 0x20, 0, 0x24]);
        }
        let mut expected = vec![-123.; positions * rows + 8];
        for t in 0..positions {
            // Sparse dyadic inputs keep all partial sums exactly representable.
            let x: Vec<_> = (0..width)
                .map(|i| match (i * 7 + i / 13 + t) % 5 {
                    0 => 1.,
                    1 => -1.,
                    _ => 0.,
                })
                .collect();
            let start = 4 + t * rows;
            q4k_gemv(&matrix, &x, &mut expected[start..start + rows]).unwrap();
        }
        for (i, y) in expected.into_iter().enumerate() {
            assert_eq!(actual.next(), Some(y), "width {width}, output {i}");
        }
    }
    assert_eq!(actual.next(), None);
}
