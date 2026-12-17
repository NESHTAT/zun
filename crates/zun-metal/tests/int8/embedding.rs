use super::checkpoint::Checkpoint;
use serde_json::{Value, json};
use zun_core::inkling::embedding::{Row, decode};

// Vocabulary entries: Hello, space-world, !, space-Mac, space-Metal.
const IDS: [u32; super::STEPS] = [32269, 150770, 0, 152478, 165833];

pub(super) fn fixtures(file: &Checkpoint) -> Vec<(Value, Vec<f32>)> {
    rows(file, &IDS)
}

pub(super) fn rows(file: &Checkpoint, ids: &[u32]) -> Vec<(Value, Vec<f32>)> {
    let prefix = "decoder.embedding.input_embedding";
    let spec: Value = serde_json::from_str(
        file.index["__metadata__"][format!("{prefix}.spec")]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        spec,
        json!({"type":"HybridSpec","quantization_spec":{"type":"OutputStackSpec","parts":[
        {"rows":9984,"spec":{"type":"IntSpec","bits":8,"group_size":64,"is_symmetric":true,"layout":"input_output"}},
        {"rows":190074,"spec":{"type":"IntSpec","bits":4,"group_size":64,"is_symmetric":false,"layout":"input_output"}}],
        "has_row_positions":true},"adapter_spec":null,"incoherence_spec":{"type":"HadamardSpec","block_size":128,"processing_mode":"output"}})
    );
    let (map, positions) = file.read(
        &format!("{prefix}.quantized.row_positions"),
        "U32",
        &[200058],
        0,
        200058 * 4,
    );
    let map = map
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&b| u32::from_le_bytes(b))
        .collect::<Vec<_>>();
    let (signs, offset) = file.read(
        &format!("{prefix}.incoherence_signs.output_signs"),
        "I32",
        &[2304],
        0,
        9216,
    );
    let signs = signs
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&b| i32::from_le_bytes(b))
        .collect::<Vec<_>>();
    let read = |part: usize, name: &str, cols: usize, row: Option<usize>| {
        let rows = [9984, 190074][part];
        let (dtype, stride) = if name == "scales" {
            ("BF16", cols * 2)
        } else {
            ("U8", cols)
        };
        file.read(
            &format!("{prefix}.quantized.parts.{part}.{name}"),
            dtype,
            &[rows, cols],
            row.unwrap_or(0) * stride,
            if row.is_some() { stride } else { 0 },
        )
    };
    let layout = json!({"positions":positions,"signs":offset,
        "codes8":read(0,"weights",2304,None).1,"scales8":read(0,"scales",36,None).1,
        "codes4":read(1,"weights",1152,None).1,"scales4":read(1,"scales",36,None).1,
        "zeros4":read(1,"zero_points",18,None).1});
    ids.iter()
        .copied()
        .map(|id| {
            let (part, row, width) = match Row::lookup(id, &map).unwrap() {
                Row::Symmetric8(r) => (0, r, 2304),
                Row::Affine4(r) => (1, r, 1152),
            };
            let codes = read(part, "weights", width, Some(row)).0;
            let bytes = read(part, "scales", 36, Some(row)).0;
            let scales = bytes
                .as_chunks::<2>()
                .0
                .iter()
                .map(|&b| u16::from_le_bytes(b))
                .collect::<Vec<_>>();
            let zeros: Option<[u8; 18]> =
                (part == 1).then(|| read(part, "zero_points", 18, Some(row)).0.try_into().unwrap());
            let values = decode(
                &codes,
                scales.as_slice().try_into().unwrap(),
                zeros.as_ref(),
                signs.as_slice().try_into().unwrap(),
            )
            .unwrap();
            let mut sample = layout.clone();
            sample["token"] = json!(id);
            println!("token {id}: part {part}, row {row}");
            (sample, values.to_vec())
        })
        .collect()
}
