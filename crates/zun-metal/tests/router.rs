#![cfg(target_os = "macos")]

#[path = "support/checkpoint.rs"]
mod checkpoint;
mod support;

use serde_json::json;
use zun_core::backend::cpu::route_inkling;

#[test]
#[ignore = "requires Metal; optionally set ZUN_INKLING_FILE"]
fn top_eight() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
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
            expected.push(routes);
            cases.push(json!({"width":2304,"vector":input,"router":{"file":file.identity,"matrix":matrix,"bias":bias,"signs":offset}}));
        }
    }
    let mut bias = vec![0.; 128];
    bias[127] = 1.;
    let input = vec![1.; 2304];
    expected.push(route_inkling(&input, &vec![0; 128 * 2304], &bias, None).unwrap());
    cases.push(json!({"width":2304,"vector":input,"values":bias}));
    let source = [zun_metal::INT8, zun_metal::ROUTER].join("\n");
    let actual = support::run("inkling_router", &source, cases);
    assert_eq!(actual.len(), expected.len());
    let mut peak = 0f32;
    for (row, routes) in actual.iter().zip(expected) {
        assert_eq!(row.len(), 16);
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
