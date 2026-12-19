//! Load only the final reader, retaining the validated checkpoint descriptor.
use super::{Model, invalid};
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

pub struct Qwen4Head {
    pub norm_offsets: Vec<f32>,
    pub down: Qwen4Linear,
    pub up: Qwen4Linear,
}

pub struct Qwen4Linear {
    pub codes: Vec<u8>,
    pub scales: Vec<u16>,
    pub input_signs: Vec<i32>,
    pub output_signs: Vec<i32>,
}

fn validate(spec: Option<&str>, quant: Option<&str>) -> io::Result<()> {
    let bad = || invalid("unsupported Qwen4 residual head encoding");
    let spec: serde_json::Value = serde_json::from_str(spec.ok_or_else(bad)?)?;
    let q: serde_json::Value = serde_json::from_str(quant.ok_or_else(bad)?)?;
    let h = &spec["incoherence_spec"];
    if spec["type"] != "HybridSpec"
        || !spec["adapter_spec"].is_null()
        || spec["quantization_spec"] != q
        || q["type"] != "IntSpec"
        || q["bits"] != 8
        || q["group_size"] != 64
        || q["is_symmetric"] != true
        || q["layout"] != "output_input"
        || h["type"] != "HadamardSpec"
        || h["block_size"] != 32
        || h["processing_mode"] != "input_output"
    {
        return Err(bad());
    }
    Ok(())
}

impl Qwen4Head {
    pub fn open(root: &Path, name: &str) -> io::Result<Self> {
        let (model, mut file) = Model::open_bundle(root, name)?;
        // Bounds all nine reads by the fixed shapes before allocating.
        model.qwen4_layout()?;
        let s = &model.weights.specs;
        validate(s.down.as_deref(), s.down_quant.as_deref())?;
        validate(s.up.as_deref(), s.up_quant.as_deref())?;
        let mut bytes = |suffix: &str| -> io::Result<Vec<u8>> {
            let key = format!("decoder.transformer.residual_head.reader.{suffix}");
            let [start, end] = model.weights.index[&key].data_offsets;
            file.seek(SeekFrom::Start(start))?;
            let mut data = vec![0; (end - start) as usize];
            file.read_exact(&mut data)?;
            Ok(data)
        };
        let norm_offsets: Vec<_> = bytes("norm.scales")?
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&x| f32::from_le_bytes(x))
            .collect();
        if norm_offsets.iter().any(|x| !x.is_finite()) {
            return Err(invalid("non-finite Qwen4 head norm"));
        }
        let mut linear = |direction: &str| -> io::Result<Qwen4Linear> {
            let base = format!("{direction}_projection.weights");
            let scales: Vec<_> = bytes(&format!("{base}.quantized.scales"))?
                .as_chunks::<2>()
                .0
                .iter()
                .map(|&x| u16::from_le_bytes(x))
                .collect();
            if scales.iter().any(|&x| !(1..0x7f80).contains(&x)) {
                return Err(invalid("invalid Qwen4 head BF16 scale"));
            }
            let mut signs = |side: &str| -> io::Result<Vec<i32>> {
                bytes(&format!("{base}.incoherence_signs.{side}_signs"))?
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|&x| match i32::from_le_bytes(x) {
                        v @ (-1 | 1) => Ok(v),
                        _ => Err(invalid("invalid Qwen4 head sign")),
                    })
                    .collect()
            };
            Ok(Qwen4Linear {
                input_signs: signs("input")?,
                output_signs: signs("output")?,
                scales,
                codes: bytes(&format!("{base}.quantized.weights"))?,
            })
        };
        Ok(Self {
            norm_offsets,
            down: linear("down")?,
            up: linear("up")?,
        })
    }
}
