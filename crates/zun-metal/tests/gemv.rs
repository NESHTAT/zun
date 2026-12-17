#![cfg(target_os = "macos")]

mod support;
use serde_json::json;
use zun_core::backend::cpu;

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn projections_match_reference() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut seed = 12345u32;
    let mut sample = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 8) as f32 / 8388608. - 1.
    };
    // Include partial SIMD groups, an incomplete final threadgroup and both
    // orientations of a small projection with the Inkling hidden width.
    for (rows, width) in [(1, 1), (3, 31), (4, 32), (5, 33), (17, 129), (9, 2304), (2304, 9)] {
        let matrix: Vec<_> = (0..rows * width).map(|_| sample()).collect();
        let vector: Vec<_> = (0..width).map(|_| sample()).collect();
        let mut y = vec![0.; rows];
        cpu::gemv(&matrix, &vector, &mut y).unwrap();
        cases.push(json!({"input": matrix, "width": width, "vector": vector}));
        expected.push(y);
    }
    let actual = support::run("gemv", zun_metal::GEMV, cases);
    assert_eq!(actual.len(), expected.len());
    let mut max_error = 0f32;
    let mut count = 0;
    for (case, (gpu, reference)) in actual.iter().zip(expected).enumerate() {
        assert_eq!(gpu.len(), reference.len());
        for (i, (&a, b)) in gpu.iter().zip(reference).enumerate() {
            let error = (a - b).abs();
            assert!(
                error <= 1e-5 + 2e-6 * b.abs(),
                "case {case}, row {i}: Metal {a}, CPU {b}"
            );
            max_error = max_error.max(error);
            count += 1;
        }
    }
    println!("{count} dot products, maximum absolute error {max_error:e}");
}
