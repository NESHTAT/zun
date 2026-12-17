#![cfg(target_os = "macos")]

#[path = "support/checkpoint.rs"]
mod checkpoint;
#[path = "int8/embedding.rs"]
mod embedding;
#[path = "int8/gate.rs"]
mod gate;
#[path = "int8/prefix.rs"]
mod prefix;
#[path = "int8/router.rs"]
mod router;
mod support;
#[path = "int8/vocabulary.rs"]
mod vocabulary;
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

fn sources() -> String {
    [
        zun_metal::INT8,
        zun_metal::EMBEDDING,
        zun_metal::CONV4,
        zun_metal::ATTENTION,
        zun_metal::RMS_NORM,
        zun_metal::RESIDUAL,
        zun_metal::ROUTER,
        zun_metal::NVFP4_GEMV,
        zun_metal::EXPERTS,
    ]
    .join("\n")
}

fn compare(
    cases: Vec<Value>,
    expected: Vec<Vec<f32>>,
    layer: &[router::LayerReference],
    embeddings: &[(Value, Vec<f32>)],
) -> Vec<Vec<f32>> {
    let actual = support::run("int8_gemv", &sources(), cases);
    let end = expected.len() + layer.len();
    assert_eq!(actual.len(), end + embeddings.len());
    router::check_layer(layer, &actual[expected.len()..end]);
    let mut error = 0f32;
    for (gpu, (_, cpu)) in actual[end..].iter().zip(embeddings) {
        assert_eq!(gpu.len(), 2304);
        for (&a, &b) in gpu.iter().zip(cpu) {
            let diff = (a - b).abs();
            assert!(diff <= 1e-6 + 3e-6 * b.abs(), "embedding: Metal {a}, CPU {b}");
            error = error.max(diff);
        }
    }
    if !embeddings.is_empty() {
        println!(
            "embeddings: {} values, maximum error {error:e}",
            embeddings.len() * 2304
        );
    }
    let mut peaks = std::collections::BTreeMap::<usize, (usize, f32)>::new();
    for (sample, (gpu, reference)) in actual.iter().zip(expected).enumerate() {
        assert_eq!(gpu.len(), reference.len());
        let mut peak = 0f32;
        for (i, (&a, b)) in gpu.iter().zip(reference).enumerate() {
            let error = (a - b).abs();
            assert!(
                error <= 1e-5 + 3e-6 * b.abs(),
                "sample {sample}, row {i}: Metal {a}, CPU {b}"
            );
            peak = peak.max(error);
        }
        let entry = peaks.entry(gpu.len()).or_default();
        entry.0 += gpu.len();
        entry.1 = entry.1.max(peak);
    }
    for (width, (count, peak)) in peaks {
        println!("width {width}: {count} values, maximum absolute error {peak:e}");
    }
    actual
}

const STEPS: usize = 5;

/// Recompute the chronological prefix independently of both GPU rings.
fn sequence(
    file: &checkpoint::Checkpoint,
    layer: usize,
    expected: &[Vec<f32>],
    base: usize,
    steps: usize,
) -> Vec<(Value, Vec<f32>, Vec<f32>)> {
    use zun_core::inkling::{AttentionInput, gate_output, normalize_heads};
    let local = layer % 6 != 5;
    let rows: Vec<_> = (0..steps)
        .map(|t| {
            let i = base + t;
            if local {
                AttentionInput::local(&expected[i]).unwrap()
            } else {
                AttentionInput::full(&expected[i], &expected[i + steps], &expected[i + 2 * steps]).unwrap()
            }
        })
        .collect();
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
    let convolve = |key: bool, filter: &[f32]| {
        let mut input = Vec::new();
        let mut taps = Vec::new();
        for r in &rows {
            let kv = if key { &r.key } else { &r.value };
            input.extend_from_slice(kv.states);
            if let Some(delta) = kv.taps {
                taps.extend_from_slice(delta);
            }
        }
        let mut y = vec![0.; input.len()];
        if local {
            cpu::conv4(&input, filter, 1024, &mut y)
        } else {
            cpu::conv4_dynamic(&input, filter, 1024, &taps, &mut y)
        }
        .unwrap();
        y
    };
    let mut keys = convolve(true, &key_filter);
    let mut values = convolve(false, &value_filter);
    // Deliberately shorten the local window to force eviction on the last step.
    let window = local.then_some(if steps == STEPS { 4 } else { 1024 });
    let mut cursor = zun_core::kv::Cursor::new(steps, window).unwrap();
    let mut results = Vec::with_capacity(steps);
    for (t, row) in rows.iter().enumerate() {
        let range = t * 1024..(t + 1) * 1024;
        let mut q = *row.query;
        normalize_heads(
            &mut q,
            (&mut keys[range.clone()]).try_into().unwrap(),
            (&mut values[range.clone()]).try_into().unwrap(),
        );
        let mut output = [0.; 3072];
        cpu::Attention {
            width: 128,
            groups: 8,
            window,
            keys: &keys[..range.end],
            values: &values[..range.end],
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
        let slots = cursor.advance().unwrap();
        let block = json!({
            "stack":base+t,"stride":steps,"position":t,
            "step":{"first":slots.first,"count":slots.count,"capacity":slots.capacity,"written":slots.written},
            "keyFilter":(t==0).then_some(&key_filter),
            "valueFilter":(t==0).then_some(&value_filter),
            "profiles":(t==0).then_some(&profiles)
        });
        results.push((
            block,
            [q.as_slice(), &keys[range.clone()], &values[range]].concat(),
            output.to_vec(),
        ));
    }
    results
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
    compare(cases, expected, &[], &[]);
}

#[test]
#[ignore = "set ZUN_INKLING_FILE to a trusted Inkling Mini safetensors file"]
fn inkling_qkvg() {
    check_sequence(false);
}

#[test]
#[ignore = "set ZUN_INKLING_FILE to a trusted Inkling Mini safetensors file"]
fn inkling_tokens() {
    check_sequence(true);
}

fn check_sequence(tokens: bool) {
    let Some(file) = checkpoint::Checkpoint::open("ZUN_INKLING_FILE") else {
        eprintln!("Skipping local projections: ZUN_INKLING_FILE is unset");
        return;
    };
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut original = Vec::new();
    let mut outputs = Vec::new();
    let embeddings = if tokens {
        embedding::fixtures(&file)
    } else {
        Vec::new()
    };
    for (layer, projection, rows) in [
        (0, "qkvg_projection", 8600),
        (5, "qkvg_projection", 6552),
        (5, "key_value_projections.0", 1056),
        (5, "key_value_projections.1", 1056),
        (0, "out_projection", 2304),
        (5, "out_projection", 2304),
    ] {
        let matrix = load_projection(&file, layer, projection, rows);
        let width = matrix.signs.len();
        let mut sequence = (projection == "out_projection").then(|| {
            sequence(&file, layer, &expected, if layer == 0 { 0 } else { STEPS }, STEPS).into_iter()
        });
        for t in 0..STEPS {
            let block = sequence.as_mut().map(|seq| {
                let (block, prepared, gated) = seq.next().unwrap();
                expected.push(prepared);
                expected.push(gated);
                block
            });
            let normalize = layer == 0 && projection == "qkvg_projection";
            let token = embeddings.get(t).filter(|_| normalize);
            let input: Vec<_> = if let Some((_, row)) = token {
                row.clone()
            } else if block.is_some() {
                expected.last().unwrap().clone()
            } else {
                (0..width)
                    .map(|i| ((i * (73 + 2 * t) + layer + 31 * t) % 257) as f32 / 127.9 - 1.)
                    .collect()
            };
            let mut normalized = vec![0.; width];
            let x = if normalize {
                original.push(input.clone());
                cpu::rms_norm(&input, width, None, 1e-6, &mut normalized).unwrap();
                &normalized
            } else {
                &input
            };
            if layer == 0 && block.is_some() {
                outputs.push(expected.len());
            }
            expected.push(matrix.apply(x));
            cases.push(json!({
                "width":width,"vector":(block.is_none() && token.is_none()).then_some(input),"block":block,"normalizeInput":normalize,
                "embedding":token.map(|(layout,_)|layout),
                "mapped":matrix.layout
            }));
        }
    }
    use zun_core::inkling::AttentionInput;
    let layer = router::first_layer(&file, &original, &expected, &outputs, &mut cases);
    let gpu = compare(cases, expected, &layer, &embeddings);
    let local = AttentionInput::local(&gpu[0]).unwrap();
    let full = AttentionInput::full(&gpu[STEPS], &gpu[2 * STEPS], &gpu[3 * STEPS]).unwrap();
    assert!(local.key.taps.is_none());
    assert_ne!(full.key.taps.unwrap(), full.value.taps.unwrap());
}

struct Matrix {
    codes: Vec<u8>,
    scales: Vec<u16>,
    signs: Vec<i32>,
    output_signs: Option<Vec<i32>>,
    layout: Value,
}

impl Matrix {
    fn apply(&self, x: &[f32]) -> Vec<f32> {
        let raw = reference(&self.codes, &self.scales, &self.signs, x);
        if let Some(polarity) = &self.output_signs {
            let mut restored = vec![0.; raw.len()];
            cpu::inverse_hadamard32(&raw, polarity, &mut restored).unwrap();
            restored
        } else {
            raw
        }
    }
}

fn load_projection(file: &checkpoint::Checkpoint, layer: usize, projection: &str, rows: usize) -> Matrix {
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
    let output_signs = (mode == "input_output").then(|| {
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
        (polarity, offset)
    });
    let layout = json!({"file":file.identity,"rows":rows,"packed":w,"scales":s,
                    "signs":d,"outputSigns":output_signs.as_ref().map(|p|p.1)});
    Matrix {
        codes,
        scales,
        signs,
        output_signs: output_signs.map(|p| p.0),
        layout,
    }
}
