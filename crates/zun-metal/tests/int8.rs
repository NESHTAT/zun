#![cfg(target_os = "macos")]

#[path = "support/checkpoint.rs"]
mod checkpoint;
mod support;
use serde_json::{Value, json};
use zun_core::backend::cpu;

fn reference(codes: &[u8], scales: &[u16], signs: &[i32], input: &[f32]) -> Vec<f32> {
    let mut rotated = vec![0.; input.len()];
    cpu::hadamard32(input, signs, &mut rotated).unwrap();
    let mut output = vec![0.; codes.len() / input.len()];
    cpu::int8_gemv(codes, scales, &rotated, &mut output).unwrap();
    assert!(output.iter().any(|v| v.abs() > 1e-5));
    output
}

fn compare(cases: Vec<Value>, expected: Vec<Vec<f32>>) {
    let actual = support::run("int8_gemv", zun_metal::INT8, cases);
    assert_eq!(actual.len(), expected.len());
    for (gpu, reference) in actual.iter().zip(expected) {
        assert_eq!(gpu.len(), reference.len());
        let mut peak = 0f32;
        for (i, (&a, b)) in gpu.iter().zip(reference).enumerate() {
            let error = (a - b).abs();
            assert!(error <= 1e-5 + 3e-6 * b.abs(), "row {i}: Metal {a}, CPU {b}");
            peak = peak.max(error);
        }
        println!(
            "{} signed H32 + INT8 outputs, maximum absolute error {peak:e}",
            gpu.len()
        );
    }
}

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn signed_projection() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut state = 27u32;
    let mut next = || {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        state >> 8
    };
    for (width, rows) in [(64, 1), (128, 5), (2304, 9), (3072, 4)] {
        let codes: Vec<_> = (0..width * rows).map(|_| next() as u8).collect();
        let scales: Vec<_> = (0..width * rows / 64)
            .map(|_| 0x3800 + (next() % 512) as u16)
            .collect();
        let signs: Vec<_> = (0..width).map(|_| if next() & 1 == 0 { 1 } else { -1 }).collect();
        let input: Vec<_> = (0..width).map(|_| next() as f32 / 8388608. - 1.).collect();
        expected.push(reference(&codes, &scales, &signs, &input));
        cases.push(json!({"width":width,"vector":input,"packed":codes,"bf16":scales,"signs":signs}));
    }
    compare(cases, expected);
}

#[test]
#[ignore = "set ZUN_INKLING_FILE to a trusted Inkling Mini safetensors file"]
fn inkling_qkvg() {
    let Some(file) = checkpoint::Checkpoint::open("ZUN_INKLING_FILE") else {
        eprintln!("Skipping local projections: ZUN_INKLING_FILE is unset");
        return;
    };
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let width = 2304;
    for (layer, rows) in [(0, 8600), (5, 6552)] {
        let name = format!("decoder.transformer.layers.{layer}.mixer.body.qkvg_projection.weights");
        let spec: Value = serde_json::from_str(
            file.index["__metadata__"][format!("{name}.spec")]
                .as_str()
                .unwrap(),
        )
        .unwrap();
        assert_eq!(
            spec["quantization_spec"],
            json!({"type":"IntSpec","bits":8,"group_size":64,
            "is_symmetric":true,"layout":"output_input"})
        );
        assert_eq!(
            spec["incoherence_spec"],
            json!({"type":"HadamardSpec","block_size":32,"processing_mode":"input"})
        );
        assert!(spec["adapter_spec"].is_null());
        let (codes, w) = file.read(
            &format!("{name}.quantized.weights"),
            "U8",
            &[rows, width],
            0,
            rows * width,
        );
        let (scales, s) = file.read(
            &format!("{name}.quantized.scales"),
            "BF16",
            &[36, rows],
            0,
            rows * 72,
        );
        let (signs, d) = file.read(
            &format!("{name}.incoherence_signs.input_signs"),
            "I32",
            &[width],
            0,
            width * 4,
        );
        let scales: Vec<_> = scales
            .as_chunks::<2>()
            .0
            .iter()
            .map(|&b| u16::from_le_bytes(b))
            .collect();
        let signs: Vec<_> = signs
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&b| i32::from_le_bytes(b))
            .collect();
        let input: Vec<_> = (0..width)
            .map(|i| ((i * 73 + layer) % 257) as f32 / 127.9 - 1.)
            .collect();
        expected.push(reference(&codes, &scales, &signs, &input));
        cases.push(json!({"width":width,"vector":input,"mapped":{
            "file":file.identity,"rows":rows,"packed":w,"scales":s,"signs":d
        }}));
    }
    compare(cases, expected);
}
