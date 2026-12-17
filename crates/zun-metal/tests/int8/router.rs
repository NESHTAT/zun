use super::{checkpoint, support};

use serde_json::json;
use zun_core::backend::cpu::{Route, nvfp4_gemv, route_inkling};
use zun_core::inkling::{expert_activation, mix_experts};

fn expert_projection(
    file: &checkpoint::Checkpoint,
    name: &str,
    id: usize,
    input: &[f32],
    output: &mut [f32; 2304],
) -> serde_json::Value {
    let spec: serde_json::Value = serde_json::from_str(
        file.index["__metadata__"][format!("{name}.spec")]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    let tensor = |suffix: &str, dtype: &str, shape: &[usize], bytes: usize| {
        let (data, offset) = file.read(&format!("{name}.{suffix}"), dtype, shape, id * bytes, bytes);
        (data, offset - (id * bytes) as u64)
    };
    let width = input.len();
    if spec["type"] == "HybridSpec" {
        use zun_core::backend::cpu::{hadamard32, int4_gemv, inverse_hadamard32};
        assert_eq!(
            spec,
            json!({"type":"HybridSpec","quantization_spec":{"type":"IntSpec","bits":4,"group_size":64,"is_symmetric":false,"layout":"output_input"},"adapter_spec":null,"incoherence_spec":{"type":"HadamardSpec","block_size":32,"processing_mode":"input_output"}})
        );
        let (codes, w) = tensor(
            "quantized.weights",
            "U8",
            &[128, 2304, width / 2],
            2304 * width / 2,
        );
        let (bits, s) = tensor(
            "quantized.scales",
            "BF16",
            &[128, width / 64, 2304],
            2304 * width / 32,
        );
        let (zeros, z) = tensor(
            "quantized.zero_points",
            "U8",
            &[128, width / 64, 1152],
            2304 * width / 128,
        );
        let (ins, i) = file.read(
            &format!("{name}.incoherence_signs.input_signs"),
            "I32",
            &[width],
            0,
            width * 4,
        );
        let (outs, o) = tensor("incoherence_signs.output_signs", "I32", &[128, 2304], 2304 * 4);
        let signs = |bytes: &[u8]| {
            bytes
                .as_chunks::<4>()
                .0
                .iter()
                .map(|&b| i32::from_le_bytes(b))
                .collect::<Vec<_>>()
        };
        let scales = bits
            .as_chunks::<2>()
            .0
            .iter()
            .map(|&b| u16::from_le_bytes(b))
            .collect::<Vec<_>>();
        let mut rotated = vec![0.; width];
        let mut raw = [0.; 2304];
        hadamard32(input, &signs(&ins), &mut rotated).unwrap();
        int4_gemv(&codes, &scales, &zeros, &rotated, &mut raw).unwrap();
        inverse_hadamard32(&raw, &signs(&outs), output).unwrap();
        return json!({"packed":w,"scales":s,"zeros":z,"inputSigns":i,"outputSigns":o});
    }
    assert_eq!(
        spec,
        json!({"type":"MicrofloatSpec","bits":4,"group_size":16,"scale_mode":"nvfp4","layout":"output_input"})
    );
    let (codes, w) = tensor("weights", "U8", &[128, 2304, width / 2], 2304 * width / 2);
    let (scales, s) = tensor("scales", "F8_E4M3", &[128, 2304, width / 16], 2304 * width / 16);
    let (global, g) = tensor("global_scale", "F32", &[128], 4);
    nvfp4_gemv(
        &codes,
        &scales,
        f32::from_le_bytes(global.try_into().unwrap()),
        input,
        output,
    )
    .unwrap();
    json!({"packed":w,"scales":s,"global":g})
}

pub(super) fn mixture(
    file: &checkpoint::Checkpoint,
    prefix: &str,
    input: &[f32],
    routes: &[Route; 8],
) -> (serde_json::Value, Vec<f32>) {
    let mut rows = [[0.; 2304]; 8];
    let mut layout = None;
    for (row, route) in rows.iter_mut().zip(routes) {
        let mut projected = [0.; 2304];
        let mut hidden = [0.; 1152];
        let up = expert_projection(
            file,
            &format!("{prefix}.routed_experts.up_projection.weights"),
            route.expert,
            input,
            &mut projected,
        );
        expert_activation(&projected, &mut hidden);
        let down = expert_projection(
            file,
            &format!("{prefix}.routed_experts.down_projection.weights"),
            route.expert,
            &hidden,
            row,
        );
        let metadata = json!({"up":up,"down":down});
        assert_eq!(layout.get_or_insert_with(|| metadata.clone()), &metadata);
        assert!(row.iter().any(|v| v.abs() > 1e-5));
    }
    let mut mixed = [0.; 2304];
    mix_experts(&rows, &routes.each_ref().map(|r| r.weight), &mut mixed);
    let mut expected = rows.as_flattened().to_vec();
    expected.extend(mixed);
    (layout.unwrap(), expected)
}

pub(super) struct LayerReference {
    routes: [Route; 8],
    values: Vec<f32>,
    running: [f32; 2304],
    read: [f32; 2304],
    normalized: [f32; 2304],
    updated: [f32; 2304],
}

pub(super) fn first_layer(
    file: &checkpoint::Checkpoint,
    original: &[Vec<f32>],
    expected: &[Vec<f32>],
    outputs: &[usize],
    cases: &mut Vec<serde_json::Value>,
) -> Vec<LayerReference> {
    use zun_core::backend::cpu::{conv4, rms_norm};
    use zun_core::inkling::residual_read;
    let prefix = "decoder.transformer.layers.0";
    let load = |name: &str, shape: &[usize]| {
        let (data, _) = file.read(
            &format!("{prefix}.{name}"),
            "F32",
            shape,
            0,
            shape.iter().product::<usize>() * 4,
        );
        data.as_chunks::<4>()
            .0
            .iter()
            .map(|&b| f32::from_le_bytes(b))
            .collect::<Vec<_>>()
    };
    let mixer = load("mixer.output_conv.weights", &[2304, 4]);
    let mlp = load("mlp.output_conv.weights", &[2304, 4]);
    let query = load("mlp.connection.scaled_query", &[2304]);
    let scale = load("mlp.pre_norm.scales", &[2304]);
    assert_eq!(outputs.len(), super::STEPS);
    assert_eq!(original.len(), outputs.len());
    // The oracle uses batch convolutions, independent of both streaming rings.
    let attention = outputs
        .iter()
        .flat_map(|&i| expected[i].iter().copied())
        .collect::<Vec<_>>();
    let mut filtered = vec![0.; attention.len()];
    conv4(&attention, &mixer, 2304, &mut filtered).unwrap();
    let body = format!("{prefix}.mlp.body");
    let (matrix_bytes, matrix) = file.read(
        &format!("{body}.router.weights.weights"),
        "BF16",
        &[128, 2304],
        0,
        128 * 2304 * 2,
    );
    let (bias_bytes, bias) = file.read(&format!("{body}.expert_bias"), "F32", &[128], 0, 512);
    let weights = matrix_bytes
        .as_chunks::<2>()
        .0
        .iter()
        .map(|&b| u16::from_le_bytes(b))
        .collect::<Vec<_>>();
    let shifts = bias_bytes
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&b| f32::from_le_bytes(b))
        .collect::<Vec<_>>();
    let mut references = Vec::with_capacity(outputs.len());
    let mut mixtures = Vec::with_capacity(filtered.len());
    let params = json!({"mixerFilter":mixer,"mlpFilter":mlp,"query":query,"scale":scale});
    for (t, &index) in outputs.iter().enumerate() {
        let running = filtered.as_chunks::<2304>().0[t];
        let read = residual_read(
            &[original[t].as_slice().try_into().unwrap(), &running],
            query.as_slice().try_into().unwrap(),
        )
        .unwrap();
        let mut normalized = [0.; 2304];
        rms_norm(&read, 2304, Some(&scale), 1e-6, &mut normalized).unwrap();
        let routes = route_inkling(&normalized, &weights, &shifts, None).unwrap();
        let (experts, values) = mixture(file, &body, &normalized, &routes);
        mixtures.extend_from_slice(&values[8 * 2304..]);
        cases.push(json!({"width":2304,
            "firstLayer":{"position":t,"attention":index,"parameters":(t==0).then_some(&params)},
            "router":{"file":file.identity,"matrix":matrix,"bias":bias,"experts":experts}}));
        references.push(LayerReference {
            routes,
            values,
            running,
            read,
            normalized,
            updated: [0.; 2304],
        });
    }
    conv4(&mixtures, &mlp, 2304, &mut filtered).unwrap();
    for (r, update) in references.iter_mut().zip(filtered.as_chunks::<2304>().0) {
        r.updated = std::array::from_fn(|i| r.running[i] + update[i]);
    }
    references
}

pub(super) fn check_layer(expected: &[LayerReference], actual: &[Vec<f32>]) {
    let mut peaks = std::collections::BTreeMap::<&str, (usize, f32)>::new();
    for (t, (r, row)) in expected.iter().zip(actual).enumerate() {
        assert_eq!(row.len(), 16 + 13 * 2304);
        for (i, route) in r.routes.iter().enumerate() {
            assert_eq!(row[i], route.expert as f32, "step {t}, rank {i}");
            assert!((row[8 + i] - route.weight).abs() < 3e-6);
        }
        let mut result = &row[16..];
        for (name, reference) in [
            ("experts", &r.values[..8 * 2304]),
            ("mixture", &r.values[8 * 2304..]),
            ("mixer convolution", &r.running),
            ("AttnRes", &r.read),
            ("MLP input", &r.normalized),
            ("layer 0 running block", &r.updated),
        ] {
            let (gpu, rest) = result.split_at(reference.len());
            result = rest;
            let mut peak = 0f32;
            for (&a, &b) in gpu.iter().zip(reference) {
                let err = (a - b).abs();
                assert!(
                    err <= 1e-5 + 3e-6 * b.abs(),
                    "step {t}, {name}: Metal {a}, CPU {b}"
                );
                peak = peak.max(err);
            }
            let entry = peaks.entry(name).or_default();
            entry.0 += reference.len();
            entry.1 = entry.1.max(peak);
        }
    }
    for (name, (count, peak)) in peaks {
        println!("{name}: {count} values, maximum error {peak:e}");
    }
}

#[test]
#[ignore = "requires Metal; optionally set ZUN_INKLING_FILE"]
fn top_eight() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut references = std::collections::BTreeMap::new();
    if let Some(file) = checkpoint::Checkpoint::open("ZUN_INKLING_FILE") {
        for layer in [0, 5, 20, 23] {
            let prefix = format!("decoder.transformer.layers.{layer}.mlp.body");
            let router = format!("{prefix}.router.weights");
            let spec: serde_json::Value = serde_json::from_str(
                file.index["__metadata__"][format!("{router}.spec")]
                    .as_str()
                    .unwrap(),
            )
            .unwrap();
            let plain = json!({"type":"FullPrecisionSpec","layout":"output_input"});
            let (suffix, signs, offset) = if spec == plain {
                ("weights", None, None)
            } else {
                assert_eq!(
                    spec,
                    json!({"type":"HybridSpec","quantization_spec":plain,"adapter_spec":null,
                    "incoherence_spec":{"type":"HadamardSpec","block_size":32,"processing_mode":"input"}})
                );
                let (d, off) = file.read(
                    &format!("{router}.incoherence_signs.input_signs"),
                    "I32",
                    &[2304],
                    0,
                    9216,
                );
                let signs = d
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|&v| i32::from_le_bytes(v))
                    .collect::<Vec<_>>();
                ("quantized.weights", Some(signs), Some(off))
            };
            let (w, matrix) = file.read(
                &format!("{router}.{suffix}"),
                "BF16",
                &[128, 2304],
                0,
                128 * 2304 * 2,
            );
            let (b, bias) = file.read(&format!("{prefix}.expert_bias"), "F32", &[128], 0, 512);
            let weights = w
                .as_chunks::<2>()
                .0
                .iter()
                .map(|&v| u16::from_le_bytes(v))
                .collect::<Vec<_>>();
            let shifts = b
                .as_chunks::<4>()
                .0
                .iter()
                .map(|&v| f32::from_le_bytes(v))
                .collect::<Vec<_>>();
            let input = (0..2304)
                .map(|i| ((i * 73 + layer) % 257) as f32 / 128. - 1.)
                .collect::<Vec<_>>();
            let routes = route_inkling(&input, &weights, &shifts, signs.as_deref()).unwrap();
            println!("layer {layer}: {:?}", routes.each_ref().map(|r| r.expert));
            let experts = (layer == 0 || layer >= 20).then(|| {
                let (layout, values) = mixture(&file, &prefix, &input, &routes);
                assert_eq!(layout["up"]["zeros"].is_number(), layer >= 20);
                assert_eq!(layout["down"]["zeros"].is_number(), layer >= 20);
                references.insert(cases.len(), (layer, values));
                layout
            });
            expected.push(routes);
            cases.push(json!({"width":2304,"vector":input,"router":{"file":file.identity,"matrix":matrix,"bias":bias,"signs":offset,"experts":experts}}));
        }
    }
    let mut bias = vec![0.; 128];
    bias[127] = 1.;
    let input = vec![1.; 2304];
    expected.push(route_inkling(&input, &vec![0; 128 * 2304], &bias, None).unwrap());
    cases.push(json!({"width":2304,"vector":input,"values":bias}));
    let source = [
        zun_metal::INT8,
        zun_metal::ROUTER,
        zun_metal::NVFP4_GEMV,
        zun_metal::EXPERTS,
    ]
    .join("\n");
    let actual = support::run("inkling_router", &source, cases);
    assert_eq!(actual.len(), expected.len());
    let mut peak = 0f32;
    for (index, (row, routes)) in actual.iter().zip(expected).enumerate() {
        if let Some((layer, values)) = references.get(&index) {
            assert_eq!(row.len(), 16 + values.len());
            let mut errors = [0f32; 2];
            for (i, (&gpu, &cpu)) in row[16..].iter().zip(values).enumerate() {
                let diff = (gpu - cpu).abs();
                assert!(diff <= 1e-5 + 3e-6 * cpu.abs(), "MoE {i}: Metal {gpu}, CPU {cpu}");
                let part = usize::from(i >= 8 * 2304);
                errors[part] = errors[part].max(diff);
            }
            println!(
                "layer {layer}: 18432 expert outputs: {:e}, 2304 mixed outputs: {:e}",
                errors[0], errors[1]
            );
        } else {
            assert_eq!(row.len(), 16);
        }
        for (i, r) in routes.iter().enumerate() {
            assert_eq!(row[i], r.expert as f32);
            let diff = (row[8 + i] - r.weight).abs();
            assert!(diff < 3e-6, "expert {}: {diff}", r.expert);
            peak = peak.max(diff);
        }
    }
    println!(
        "{} matching expert IDs, maximum weight error {peak:e}",
        actual.len() * 8
    );
}
