#![cfg(target_os = "macos")]

use serde_json::json;
use std::process::{Command, Stdio};
use zun_core::backend::cpu;

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn metal_matches_reference() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    for width in [1, 31, 32, 129, 2304] {
        let mut input = vec![0.0f32; width];
        for magnitude in [1e-5, 1., 1024.] {
            input.extend((0..width).map(|i| ((i * 73 % 251) as f32 - 125.) * magnitude / 128.));
        }
        let weights: Vec<f32> = (0..width).map(|i| (i % 23) as f32 / 8. - 1.).collect();
        for scale in [None, Some(weights.as_slice())] {
            let epsilon = 1e-6f32;
            let mut reference = vec![0.; input.len()];
            cpu::rms_norm(&input, width, scale, epsilon, &mut reference).unwrap();
            cases.push(json!({"input": input, "width": width, "scale": scale, "epsilon": epsilon}));
            expected.push(reference);
        }
    }

    // Compile once and submit all cases in one command buffer. No model files or server.
    let mut child = Command::new("xcrun")
        .args(["swift", "tests/metal.swift"])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let request = json!({"source": zun_metal::RMS_NORM, "cases": cases});
    serde_json::to_writer(child.stdin.take().unwrap(), &request).unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success(), "Metal runner: {}", result.status);
    let actual: Vec<Vec<f32>> = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(actual.len(), expected.len());
    let mut max_error = 0.0f32;
    let mut count = 0;
    for (case, (gpu, reference)) in actual.iter().zip(&expected).enumerate() {
        assert_eq!(gpu.len(), reference.len());
        for (i, (&a, &b)) in gpu.iter().zip(reference).enumerate() {
            let error = (a - b).abs();
            assert!(
                error <= 2e-6 + 2e-6 * b.abs(),
                "case {case}, index {i}: Metal {a}, CPU {b}"
            );
            max_error = max_error.max(error);
            count += 1;
        }
    }
    println!("{count} values, maximum absolute error {max_error:e}");
}
