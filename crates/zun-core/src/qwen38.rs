//! Row-addressed affine vocabulary of the 27B OptiQ checkpoint.
use std::io;
use zun_model::Sharded;

const INPUT: &str = "language_model.model.embed_tokens";
const OUTPUT: &str = "language_model.lm_head";
const WIDTH: usize = 5120;
const PARAM: usize = WIDTH / 64 * 2;
const ROWS: u32 = 248_320;
pub const ROW_BYTES: usize = WIDTH + 2 * PARAM;
pub const TABLE_BYTES: u64 = ROWS as u64 * ROW_BYTES as u64;
pub const BATCH: usize = 64;
pub const OUTPUT_SCRATCH: usize = BATCH * (ROW_BYTES + size_of::<f32>());

struct Matrix<'a> {
    model: &'a Sharded,
    keys: [String; 3],
}

fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid OptiQ vocabulary")
}

impl<'a> Matrix<'a> {
    fn open(model: &'a Sharded, name: &str) -> io::Result<Self> {
        let text = &model.config["text_config"];
        let q = &model.config["quantization"];
        let spec = &q[name];
        let keys = ["weight", "scales", "biases"].map(|suffix| format!("{name}.{suffix}"));
        if model.model_type.as_deref() != Some("qwen3_5")
            || text["hidden_size"] != WIDTH
            || text["vocab_size"] != ROWS
            || text["tie_word_embeddings"] != false
            || spec["bits"] != 8
            || spec["group_size"] != 64
            || spec.get("mode").unwrap_or(&q["mode"]) != "affine"
            || model.shape(&keys[0], "U32")? != [u64::from(ROWS), (WIDTH / 4) as u64]
            || model.shape(&keys[1], "BF16")? != [u64::from(ROWS), (PARAM / 2) as u64]
            || model.shape(&keys[2], "BF16")? != [u64::from(ROWS), (PARAM / 2) as u64]
        {
            return Err(invalid());
        }
        Ok(Self { model, keys })
    }

    fn read(&self, id: u32, count: usize, buf: &mut [u8]) -> io::Result<()> {
        if id >= ROWS
            || !(1..=BATCH).contains(&count)
            || count > (ROWS - id) as usize
            || buf.len() != count * ROW_BYTES
        {
            return Err(invalid());
        }
        let (codes, params) = buf.split_at_mut(count * WIDTH);
        let (scales, biases) = params.split_at_mut(count * PARAM);
        for (key, dst) in self.keys.iter().zip([codes, scales, biases]) {
            self.model
                .read_range(key, u64::from(id) * (dst.len() / count) as u64, dst)?;
        }
        Ok(())
    }
}

pub struct Embedding<'a>(Matrix<'a>);

impl<'a> Embedding<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        Matrix::open(model, INPUT).map(Self)
    }

    /// Keep checkpoint bytes unchanged for a future packed backend.
    pub fn packed(&self, id: u32) -> io::Result<[u8; ROW_BYTES]> {
        let mut row = [0; ROW_BYTES];
        self.0.read(id, 1, &mut row)?;
        Ok(row)
    }

    pub fn row(&self, id: u32) -> io::Result<[f32; WIDTH]> {
        decode(&self.packed(id)?)
    }
}

pub struct Head<'a>(Matrix<'a>);

impl<'a> Head<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        Matrix::open(model, OUTPUT).map(Self)
    }

    /// The visitor can stop before the next read. No full logits allocation.
    pub fn scores(
        &self,
        x: &[f32; WIDTH],
        mut visit: impl FnMut(u32, &[f32]) -> io::Result<()>,
    ) -> io::Result<()> {
        let mut buf = vec![0; BATCH * ROW_BYTES];
        let mut out = [0.; BATCH];
        for start in (0..ROWS).step_by(BATCH) {
            let n = BATCH.min((ROWS - start) as usize);
            self.block(start, x, &mut buf[..n * ROW_BYTES], &mut out[..n])?;
            visit(start, &out[..n])?;
        }
        Ok(())
    }

    fn block(&self, start: u32, x: &[f32; WIDTH], buf: &mut [u8], out: &mut [f32]) -> io::Result<()> {
        let n = out.len();
        self.0.read(start, n, buf)?;
        let (codes, params) = buf.split_at(n * WIDTH);
        let (scales, biases) = params.split_at(n * PARAM);
        let value = |bytes: &[u8], i| f64::from(f32::from_le_bytes([0, 0, bytes[i], bytes[i + 1]]));
        for (i, dst) in out.iter_mut().enumerate() {
            let mut sum = 0.;
            for (g, group) in x.as_chunks::<64>().0.iter().enumerate() {
                let offset = i * PARAM + 2 * g;
                let scale = value(scales, offset);
                let bias = value(biases, offset);
                for (&v, &q) in group.iter().zip(&codes[i * WIDTH + g * 64..]) {
                    sum += f64::from(v) * (f64::from(q) * scale + bias);
                }
            }
            *dst = sum as f32;
            if !dst.is_finite() {
                return Err(invalid());
            }
        }
        Ok(())
    }
}

fn decode(row: &[u8; ROW_BYTES]) -> io::Result<[f32; WIDTH]> {
    let bf16 = |i| f32::from_le_bytes([0, 0, row[i], row[i + 1]]);
    let mut result = [0.; WIDTH];
    for (group, chunk) in result.as_chunks_mut::<64>().0.iter_mut().enumerate() {
        let scale = bf16(WIDTH + 2 * group);
        let bias = bf16(WIDTH + PARAM + 2 * group);
        for (v, &code) in chunk.iter_mut().zip(&row[group * 64..]) {
            *v = f32::from(code) * scale + bias;
            if !v.is_finite() {
                return Err(invalid());
            }
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn groups_and_last_bias() {
        let mut row = [0; ROW_BYTES];
        row[63] = 255;
        row[64] = 3;
        row[WIDTH..WIDTH + 4].copy_from_slice(&[0x80, 0xbf, 0, 0x40]);
        row[ROW_BYTES - 2..].copy_from_slice(&[0x80, 0x3f]);
        let out = decode(&row).unwrap();
        assert_eq!([out[63], out[64], out[WIDTH - 1]], [-255., 6., 1.]);
        row[ROW_BYTES - 1] = 0x7f;
        assert!(decode(&row).is_err());
    }

    #[test]
    #[ignore = "set ZUN_QWEN38_DIR; isolated output blocks, synthetic input"]
    fn local_optiq_head() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN38_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let head = Head::open(&model).unwrap();
        assert_eq!(model.prefix_bytes(OUTPUT), TABLE_BYTES);
        let x = std::array::from_fn(|i| ((i % 31) as f32 - 15.) / 32.);
        let mut calls = 0;
        let err = head
            .scores(&x, |start, values| {
                calls += 1;
                if start == 0 {
                    assert_eq!(values[0], 0.07253387570381165_f64 as f32);
                    assert_eq!(values[63], 0.41959652304649353_f64 as f32);
                    return Ok(());
                }
                assert_eq!(start, 64);
                assert_eq!(values[0], 0.045891791582107544_f64 as f32);
                Err(io::ErrorKind::Interrupted.into())
            })
            .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::Interrupted);
        assert_eq!(calls, 2);
        for (id, score) in [
            (9419, 0.023243844509124756_f64),
            (248046, -0.09059074521064758),
            (248319, -0.16784155368804932),
        ] {
            let mut out = [0.];
            head.block(id, &x, &mut [0; ROW_BYTES], &mut out).unwrap();
            assert_eq!(out[0], score as f32);
        }
        assert!(
            head.block(ROWS - 1, &x, &mut [0; ROW_BYTES * 2], &mut [0.; 2])
                .is_err()
        );
    }

    #[test]
    #[ignore = "set ZUN_QWEN38_DIR; four isolated input rows, no generation"]
    fn local_optiq_rows() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN38_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let input = Embedding::open(&model).unwrap();
        assert_eq!(model.prefix_bytes(INPUT), TABLE_BYTES);
        assert!(input.packed(ROWS).is_err());
        for (id, expected) in [
            (0, 53.3500919342041),
            (9419, 63.12809371948242),
            (248046, 47.74172115325928),
            (248319, 12.75904893875122),
        ] {
            let l1: f64 = input
                .row(id)
                .unwrap()
                .into_iter()
                .map(|x| f64::from(x.abs()))
                .sum();
            assert_eq!(l1, expected);
        }
    }
}
