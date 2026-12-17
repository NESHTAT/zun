use super::{checkpoint::Checkpoint, cpu};
use serde_json::{Value, json};

const ROOT: &str = "decoder.embedding.output_embedding";
const SIZE: usize = 200058;

pub(super) fn reference(file: &Checkpoint, input: &[f32; 2304]) -> (Value, Vec<f32>) {
    let spec: Value = serde_json::from_str(
        file.index["__metadata__"][format!("{ROOT}.spec")]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(spec["type"], "OutputStackSpec");
    assert_eq!(spec["has_row_positions"], true);
    let (map, positions) = file.read(&format!("{ROOT}.row_positions"), "U32", &[SIZE], 0, SIZE * 4);
    let mut seen = vec![false; SIZE];
    let rows = map
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&b| {
            let r = u32::from_le_bytes(b) as usize;
            assert!(r < SIZE && !std::mem::replace(&mut seen[r], true));
            r
        })
        .collect::<Vec<_>>();
    let mut layout = json!({"positions":positions});
    let mut packed = vec![0.; SIZE];
    let (high, low) = packed.split_at_mut(9984);
    for (part, out) in [high, low].into_iter().enumerate() {
        let n = out.len();
        let bits = if part == 0 { 8 } else { 4 };
        let block = if part == 0 { 128 } else { 32 };
        assert_eq!(
            spec["parts"][part],
            json!({"rows":n,"spec":{"type":"HybridSpec","adapter_spec":null,
            "quantization_spec":{"type":"IntSpec","bits":bits,"group_size":64,"is_symmetric":part==0,"layout":"output_input"},
            "incoherence_spec":{"type":"HadamardSpec","block_size":block,"processing_mode":"input"}}})
        );
        let root = format!("{ROOT}.parts.{part}");
        let (bytes, signs) = file.read(
            &format!("{root}.incoherence_signs.input_signs"),
            "I32",
            &[2304],
            0,
            9216,
        );
        layout[format!("signs{bits}")] = json!(signs);
        let signs = bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&b| i32::from_le_bytes(b))
            .collect::<Vec<_>>();
        let mut rotated = [0.; 2304];
        let width = 2304 * bits / 8;
        let stride = n.next_multiple_of(4);
        let (codes, c) = file.read(
            &format!("{root}.quantized.weights"),
            "U8",
            &[n, width],
            0,
            n * width,
        );
        let (bytes, s) = file.read(
            &format!("{root}.quantized.scales"),
            "BF16",
            &[36, stride],
            0,
            72 * stride,
        );
        layout[format!("codes{bits}")] = json!(c);
        layout[format!("scales{bits}")] = json!(s);
        // Compact each group independently; Metal uses the original pitch.
        let scales = bytes
            .as_chunks::<2>()
            .0
            .chunks_exact(stride)
            .flat_map(|group| group[..n].iter().map(|&b| u16::from_le_bytes(b)))
            .collect::<Vec<_>>();
        if part == 0 {
            cpu::hadamard128(input, &signs, &mut rotated).unwrap();
            cpu::int8_gemv(&codes, &scales, &rotated, out).unwrap();
        } else {
            let (bytes, z) = file.read(
                &format!("{root}.quantized.zero_points"),
                "U8",
                &[36, stride / 2],
                0,
                18 * stride,
            );
            layout["zeros4"] = json!(z);
            let zeros = bytes
                .chunks_exact(stride / 2)
                .flat_map(|group| &group[..n / 2])
                .copied()
                .collect::<Vec<_>>();
            cpu::hadamard32(input, &signs, &mut rotated).unwrap();
            cpu::int4_gemv(&codes, &scales, &zeros, &rotated, out).unwrap();
        }
    }
    let scores = rows
        .into_iter()
        .map(|r| (30. * (f64::from(packed[r]) / 30.).tanh()) as f32)
        .collect();
    (layout, scores)
}

pub(super) fn check(
    actual: &mut Vec<Vec<f32>>,
    scores: Vec<f32>,
    decoder: &zun_model::InklingDecoder,
) -> u32 {
    let token = actual.pop().unwrap();
    let gpu = actual.pop().unwrap();
    assert_eq!(gpu.len(), SIZE);
    let mut peak = 0f32;
    let mut best = 0;
    let mut gpu_best = 0;
    for (id, (&a, &b)) in gpu.iter().zip(&scores).enumerate() {
        let diff = (a - b).abs();
        assert!(diff <= 5e-5 + 1e-5 * b.abs(), "token {id}: CPU {b} Metal {a}");
        peak = peak.max(diff);
        if b > scores[best] {
            best = id;
        }
        if a > gpu[gpu_best] {
            gpu_best = id;
        }
    }
    assert_eq!(token, [gpu_best as f32]);
    assert_eq!(best, gpu_best);
    let mut ids = (0..SIZE).collect::<Vec<_>>();
    ids.select_nth_unstable_by(5, |&a, &b| scores[b].total_cmp(&scores[a]).then(a.cmp(&b)));
    ids[..5].sort_by(|&a, &b| scores[b].total_cmp(&scores[a]).then(a.cmp(&b)));
    println!("{SIZE} scores, maximum error {peak:e}, greedy ID {best}");
    for &id in &ids[..5] {
        let piece = decoder.bytes(id as u32).unwrap();
        println!(
            "token {id} {:?}: CPU {}, Metal {}",
            String::from_utf8_lossy(piece),
            scores[id],
            gpu[id]
        );
    }
    best as u32
}
