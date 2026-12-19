//! Read individual Qwen4 input rows from the same file used for index validation.
use super::{Model, invalid};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

const VOCAB: usize = 248_320;
const SPLIT: usize = 12_416;
const WIDTH: usize = 2048;

pub struct Qwen4Input {
    file: File,
    positions: Vec<u32>,
    signs: Vec<i32>,
    codes: [u64; 2],
    scales: [u64; 2],
    zeros: u64,
}

pub struct Qwen4Row<'a> {
    pub codes: Vec<u8>,
    pub scales: [u16; 32],
    pub zeros: Option<[u8; 16]>,
    pub signs: &'a [i32],
}

fn read(file: &mut File, offset: u64, buf: &mut [u8]) -> io::Result<()> {
    file.seek(SeekFrom::Start(offset))?;
    file.read_exact(buf)
}

fn permutation(bytes: &[u8]) -> io::Result<Vec<u32>> {
    let mut seen = vec![false; VOCAB];
    if bytes.len() != VOCAB * 4 {
        return Err(invalid("invalid Qwen4 input map size"));
    }
    bytes
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&word| {
            let id = u32::from_le_bytes(word);
            if id as usize >= VOCAB || std::mem::replace(&mut seen[id as usize], true) {
                return Err(invalid("invalid Qwen4 input permutation"));
            }
            Ok(id)
        })
        .collect()
}

impl Qwen4Input {
    pub fn open(root: &Path, name: &str) -> io::Result<Self> {
        let (model, mut file) = Model::open_bundle(root, name)?;
        model.qwen4_layout()?;
        let decoder = &model.config["decoder_config"];
        let spec: serde_json::Value = serde_json::from_str(
            model
                .weights
                .specs
                .input
                .as_deref()
                .ok_or_else(|| invalid("missing Qwen4 input spec"))?,
        )?;
        let q = &spec["quantization_spec"];
        let h = &spec["incoherence_spec"];
        if decoder["embedding_config"]["type"] != "UntiedEmbeddingConfig"
            || !decoder["embedding_config"]["input_scale"].is_null()
            || !decoder["embedding_norm_config"].is_null()
            || spec["type"] != "HybridSpec"
            || !spec["adapter_spec"].is_null()
            || h["type"] != "HadamardSpec"
            || h["block_size"] != 128
            || h["processing_mode"] != "output"
            || q["type"] != "OutputStackSpec"
            || q["has_row_positions"] != true
            || q["parts"].as_array().map(Vec::len) != Some(2)
        {
            return Err(invalid("unsupported Qwen4 input embedding"));
        }
        let offset = |suffix: &str, dtype: &str, shape: &[u64]| {
            let key = format!("decoder.embedding.input_embedding.{suffix}");
            model
                .weights
                .index
                .get(&key)
                .filter(|t| t.dtype == dtype && t.shape == shape)
                .map(|t| t.data_offsets[0])
                .ok_or_else(|| invalid("missing or incompatible Qwen4 input tensor"))
        };
        let mut codes = [0; 2];
        let mut scales = [0; 2];
        for (i, rows) in [SPLIT as u64, (VOCAB - SPLIT) as u64].into_iter().enumerate() {
            let part = &q["parts"][i];
            let s = &part["spec"];
            if part["rows"] != rows
                || s["type"] != "IntSpec"
                || s["group_size"] != 64
                || s["layout"] != "input_output"
                || s["is_symmetric"] != (i == 0)
                || s["bits"] != [8, 4][i]
            {
                return Err(invalid("unsupported Qwen4 input packing"));
            }
            codes[i] = offset(
                &format!("quantized.parts.{i}.weights"),
                "U8",
                &[rows, (WIDTH >> i) as u64],
            )?;
            scales[i] = offset(&format!("quantized.parts.{i}.scales"), "BF16", &[rows, 32])?;
        }
        let zeros = offset(
            "quantized.parts.1.zero_points",
            "U8",
            &[(VOCAB - SPLIT) as u64, 16],
        )?;
        let map = offset("quantized.row_positions", "U32", &[VOCAB as u64])?;
        let polarities = offset("incoherence_signs.output_signs", "I32", &[WIDTH as u64])?;
        let mut bytes = vec![0; VOCAB * 4];
        read(&mut file, map, &mut bytes)?;
        let positions = permutation(&bytes)?;
        bytes.truncate(WIDTH * 4);
        read(&mut file, polarities, &mut bytes)?;
        let signs: Vec<_> = bytes
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&x| i32::from_le_bytes(x))
            .collect();
        if signs.iter().any(|&v| !matches!(v, -1 | 1)) {
            return Err(invalid("invalid Qwen4 input signs"));
        }
        Ok(Self {
            file,
            positions,
            signs,
            codes,
            scales,
            zeros,
        })
    }

    pub fn row(&mut self, token: u32) -> io::Result<Qwen4Row<'_>> {
        let pos = *self
            .positions
            .get(token as usize)
            .ok_or_else(|| invalid("invalid Qwen4 token"))? as usize;
        let part = usize::from(pos >= SPLIT);
        let row = (pos - part * SPLIT) as u64;
        let stride = WIDTH >> part;
        let mut codes = vec![0; stride];
        read(&mut self.file, self.codes[part] + row * stride as u64, &mut codes)?;
        let mut raw = [0; 64];
        read(&mut self.file, self.scales[part] + row * 64, &mut raw)?;
        let scales = std::array::from_fn(|i| u16::from_le_bytes([raw[2 * i], raw[2 * i + 1]]));
        let zeros = if part == 1 {
            let mut z = [0; 16];
            read(&mut self.file, self.zeros + row * 16, &mut z)?;
            Some(z)
        } else {
            None
        };
        Ok(Qwen4Row {
            codes,
            scales,
            zeros,
            signs: &self.signs,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reject_duplicate_and_out_of_bounds_at_end_of_map() {
        let mut bytes: Vec<_> = (0..VOCAB as u32).flat_map(u32::to_le_bytes).collect();
        assert!(permutation(&bytes).is_ok());
        for bad in [0, VOCAB as u32] {
            bytes[(VOCAB - 1) * 4..].copy_from_slice(&bad.to_le_bytes());
            assert!(permutation(&bytes).is_err());
        }
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; reads map, signs and four input rows only"]
    fn local_input_boundaries() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let mut input =
            Qwen4Input::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        for pos in [0, SPLIT - 1, SPLIT, VOCAB - 1] {
            let id = input.positions.iter().position(|&x| x as usize == pos).unwrap() as u32;
            let row = input.row(id).unwrap();
            assert_eq!(row.zeros.is_some(), pos >= SPLIT);
            assert_eq!(row.codes.len(), if pos < SPLIT { WIDTH } else { WIDTH / 2 });
            assert!(row.scales.iter().all(|&x| (1..0x7f80).contains(&x)));
            println!("token={id} position={pos} codes={}", row.codes.len());
        }
        assert!(input.row(VOCAB as u32).is_err());
    }
}
