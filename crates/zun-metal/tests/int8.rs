#![cfg(target_os = "macos")]

#[path = "support/checkpoint.rs"]
mod checkpoint;
mod support;
use serde_json::{Value, json};
use zun_core::backend::cpu;

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn causal_convolution() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let fixture = checkpoint::Checkpoint::open("ZUN_INKLING_FILE");
    for (layer, width, name) in [
        (0, 7, ""),
        (0, 1024, "mixer.body.key_conv"),
        (0, 1024, "mixer.body.value_conv"),
        (0, 2304, "mixer.output_conv"),
        (0, 2304, "mlp.output_conv"),
        (5, 1024, "mixer.body.key_conv"),
        (5, 1024, "mixer.body.value_conv"),
    ] {
        let weights: Vec<f32> = if let Some(file) = fixture.as_ref().filter(|_| !name.is_empty()) {
            let key = format!("decoder.transformer.layers.{layer}.{name}.weights");
            let (bytes, _) = file.read(&key, "F32", &[width, 4], 0, width * 16);
            bytes
                .as_chunks::<4>()
                .0
                .iter()
                .map(|&b| f32::from_le_bytes(b))
                .collect()
        } else {
            (0..width * 4).map(|i| (i % 17) as f32 / 9. - 1.).collect()
        };
        let input: Vec<_> = (0..width * 7)
            .map(|i| ((i * 73) % 257) as f32 / 127.9 - 1.)
            .collect();
        let mut out = vec![0.; input.len()];
        let taps = (layer == 5).then(|| {
            (0..input.len() / 32)
                .map(|i| ((i * 37) % 101) as f32 / 64. - 0.75)
                .collect::<Vec<_>>()
        });
        if let Some(t) = &taps {
            cpu::conv4_dynamic(&input, &weights, width, t, &mut out).unwrap();
        } else {
            cpu::conv4(&input, &weights, width, &mut out).unwrap();
        }
        cases.push(json!({"input":input,"vector":weights,"width":width,"taps":taps}));
        expected.push(out);
    }
    let actual = support::run("conv4", zun_metal::CONV4, cases);
    assert_eq!(actual.len(), expected.len());
    let mut peak = 0f32;
    for (gpu, reference) in actual.iter().zip(expected) {
        assert_eq!(gpu.len(), reference.len());
        for (&a, b) in gpu.iter().zip(reference) {
            let error = (a - b).abs();
            assert!(error <= 1e-6 + 2e-6 * b.abs(), "Metal {a}, CPU {b}");
            peak = peak.max(error);
        }
    }
    println!(
        "{} conv4 values, maximum absolute error {peak:e}",
        actual.iter().map(Vec::len).sum::<usize>()
    );
}

fn reference(codes: &[u8], scales: &[u16], signs: &[i32], input: &[f32]) -> Vec<f32> {
    let mut rotated = vec![0.; input.len()];
    cpu::hadamard32(input, signs, &mut rotated).unwrap();
    let mut output = vec![0.; codes.len() / input.len()];
    cpu::int8_gemv(codes, scales, &rotated, &mut output).unwrap();
    assert!(output.iter().any(|v| v.abs() > 1e-5));
    output
}

fn compare(cases: Vec<Value>, expected: Vec<Vec<f32>>) -> Vec<Vec<f32>> {
    let source = [zun_metal::INT8, zun_metal::CONV4, zun_metal::ATTENTION].join("\n");
    let actual = support::run("int8_gemv", &source, cases);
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
            "{} projection or attention values, maximum absolute error {peak:e}",
            gpu.len()
        );
    }
    actual
}

/// Independent CPU path from projection rows through the first position.
fn first_position(file: &checkpoint::Checkpoint, layer: usize, expected: &mut Vec<Vec<f32>>) -> Value {
    use zun_core::inkling::{AttentionInput, KvInput, gate_output, normalize_heads};
    let stack = if layer == 0 { 0 } else { 1 };
    let row = if layer == 0 {
        AttentionInput::local(&expected[0]).unwrap()
    } else {
        AttentionInput::full(&expected[1], &expected[2], &expected[3]).unwrap()
    };
    let load = |name: &str, shape: [usize; 2]| {
        let key = format!("decoder.transformer.layers.{layer}.mixer.body.{name}");
        let (bytes, _) = file.read(&key, "F32", &shape, 0, shape[0] * shape[1] * 4);
        bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&b| f32::from_le_bytes(b))
            .collect::<Vec<_>>()
    };
    let key_filter = load("key_conv.weights", [1024, 4]);
    let value_filter = load("value_conv.weights", [1024, 4]);
    let profiles = load("relative_profiles", [16, 1024]);
    let convolve = |input: &KvInput<'_>, filter: &[f32]| {
        let mut y = [0.; 1024];
        match input.taps {
            Some(taps) => cpu::conv4_dynamic(input.states, filter, 1024, taps, &mut y),
            None => cpu::conv4(input.states, filter, 1024, &mut y),
        }
        .unwrap();
        y
    };
    let mut q = *row.query;
    let mut k = convolve(&row.key, &key_filter);
    let mut v = convolve(&row.value, &value_filter);
    normalize_heads(&mut q, &mut k, &mut v);
    let mut output = [0.; 3072];
    cpu::Attention {
        width: 128,
        groups: 8,
        window: (layer == 0).then_some(1024),
        keys: &k,
        values: &v,
        sinks: row.sinks,
    }
    .decode_relative(
        &q,
        cpu::RelativeBias {
            states: row.relative,
            profiles: &profiles,
        },
        &mut output,
    )
    .unwrap();
    gate_output(&mut output, row.gate);
    expected.push([q.as_slice(), &k, &v].concat());
    expected.push(output.to_vec());
    json!({"stack":stack,"keyFilter":key_filter,"valueFilter":value_filter,"profiles":profiles})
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
    for (layer, projection, rows) in [
        (0, "qkvg_projection", 8600),
        (5, "qkvg_projection", 6552),
        (5, "key_value_projections.0", 1056),
        (5, "key_value_projections.1", 1056),
        (0, "out_projection", 2304),
        (5, "out_projection", 2304),
    ] {
        let width = if projection == "out_projection" {
            3072
        } else {
            2304
        };
        let name = format!("decoder.transformer.layers.{layer}.mixer.body.{projection}.weights");
        let mode = if projection == "qkvg_projection" {
            "input"
        } else {
            "input_output"
        };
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
            json!({"type":"HadamardSpec","block_size":32,"processing_mode":mode})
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
            &[width / 64, rows],
            0,
            rows * width / 32,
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
        let block = (projection == "out_projection").then(|| first_position(&file, layer, &mut expected));
        let input: Vec<_> = if block.is_some() {
            expected.last().unwrap().clone()
        } else {
            (0..width)
                .map(|i| ((i * 73 + layer) % 257) as f32 / 127.9 - 1.)
                .collect()
        };
        let raw = reference(&codes, &scales, &signs, &input);
        let mut output_offset = None;
        if mode == "input_output" {
            let (bytes, offset) = file.read(
                &format!("{name}.incoherence_signs.output_signs"),
                "I32",
                &[rows],
                0,
                rows * 4,
            );
            let polarity: Vec<_> = bytes
                .as_chunks::<4>()
                .0
                .iter()
                .map(|&b| i32::from_le_bytes(b))
                .collect();
            let mut restored = vec![0.; rows];
            cpu::inverse_hadamard32(&raw, &polarity, &mut restored).unwrap();
            expected.push(restored);
            output_offset = Some(offset);
        } else {
            expected.push(raw);
        }
        cases.push(
            json!({"width":width,"vector":block.is_none().then_some(input),"block":block,"mapped":{
                "file":file.identity,"rows":rows,"packed":w,"scales":s,"signs":d,"outputSigns":output_offset
            }}),
        );
    }
    use zun_core::inkling::AttentionInput;
    let gpu = compare(cases, expected);
    let local = AttentionInput::local(&gpu[0]).unwrap();
    let full = AttentionInput::full(&gpu[1], &gpu[2], &gpu[3]).unwrap();
    assert!(local.key.taps.is_none());
    assert_ne!(full.key.taps.unwrap(), full.value.taps.unwrap());
}
