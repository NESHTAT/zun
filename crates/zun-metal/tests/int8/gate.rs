use super::{checkpoint, support};

use serde_json::json;
use zun_core::inkling::{MessageGate, schedule::Row};

#[test]
#[ignore = "requires Metal and ZUN_INKLING_FILE"]
fn repeated_pass_gates() {
    let Some(file) = checkpoint::Checkpoint::open("ZUN_INKLING_FILE") else {
        return;
    };
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    for (layer, body, slot) in [(6, "mixer", 2), (11, "mixer", 1), (17, "mlp", 0)] {
        let row = |seed: usize| {
            std::array::from_fn::<_, 2304, _>(|i| ((i * seed + layer) % 257) as f32 / 128. - 1.)
        };
        let x = row(47);
        let previous = [row(13), row(71)];
        let (y, layout) = blend(&file, layer, body, slot, &x, &previous);
        expected.push((layer, y));
        cases.push(json!({"width":2304,"gate":{"file":file.identity,"input":&x[..],"left":&previous[0][..],"right":&previous[1][..],"layout":layout}}));
    }
    let source = [zun_metal::RESIDUAL, zun_metal::RMS_NORM].join("\n");
    let actual = support::run("inkling_gate_blend", &source, cases);
    assert_eq!(actual.len(), expected.len());
    for (gpu, (layer, cpu)) in actual.iter().zip(expected) {
        assert_eq!(gpu.len(), 2304);
        let mut peak = 0f32;
        for (&a, b) in gpu.iter().zip(cpu) {
            let diff = (a - b).abs();
            assert!(diff <= 1e-5 + 3e-6 * b.abs(), "layer {layer}: Metal {a}, CPU {b}");
            peak = peak.max(diff);
        }
        println!("layer {layer} gate: 2304 values, maximum error {peak:e}");
    }
}

pub(super) fn blend(
    file: &checkpoint::Checkpoint,
    layer: usize,
    body: &str,
    slot: usize,
    x: &Row,
    previous: &[Row; 2],
) -> (Row, serde_json::Value) {
    let base = format!("decoder.transformer.layers.{layer}.{body}.connection.message_gates");
    let gate = format!("{base}.gates.{slot}");
    let shared = body == "mixer" && layer % 6 != 5;
    let index = if shared { 0 } else { slot };
    let (h, hidden) = file.read(
        &format!("{base}.hidden_projections.{index}.weights.weights"),
        "BF16",
        &[if shared { 192 } else { 64 }, 2304],
        if shared { slot * 64 * 2304 * 2 } else { 0 },
        64 * 2304 * 2,
    );
    let (m, message) = file.read(
        &format!("{gate}.message_projection.weights.weights"),
        "BF16",
        &[64, 2304],
        0,
        64 * 2304 * 2,
    );
    let (q, query) = file.read(&format!("{gate}.scaled_query"), "F32", &[2304], 0, 9216);
    let (fg, coefficients) = file.read(
        &format!("{gate}.forget_gain_weights"),
        "F32",
        &[2, 2304, 64],
        0,
        2 * 2304 * 64 * 4,
    );
    let floats = |x: &[u8]| {
        x.as_chunks::<4>()
            .0
            .iter()
            .map(|&b| f32::from_le_bytes(b))
            .collect::<Vec<_>>()
    };
    let bits = |x: &[u8]| {
        x.as_chunks::<2>()
            .0
            .iter()
            .map(|&b| u16::from_le_bytes(b))
            .collect::<Vec<_>>()
    };
    let y = MessageGate {
        query: floats(&q).as_slice().try_into().unwrap(),
        hidden: &bits(&h),
        message: &bits(&m),
        forget_gain: &floats(&fg),
    }
    .blend(x, previous)
    .unwrap();
    assert!(y.iter().zip(x).any(|(&a, b)| (a - b).abs() > 1e-4));
    (
        y,
        json!({"query":query,"hidden":hidden,"message":message,"coefficients":coefficients}),
    )
}
