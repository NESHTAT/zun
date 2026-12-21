//! Memory-bounded single-sequence CPU reference, not a Studio launch path.
use super::{Layer, LayerState, Reader, Sharded, Source, Streams, WIDTH, bf16, invalid, io};
use crate::qwen4::sparse::KvFormat;

const VOCAB: usize = 248_320;
const BATCH: usize = 256;
/// Four 2048-channel FP32 streams per position, 512 KiB per full chunk.
pub const PREFILL: usize = 16;
const PARAMS: usize = WIDTH / 64 * 2;

struct Matrix {
    keys: [String; 3],
    stride: usize,
}

impl Matrix {
    fn open(model: &Sharded, name: &str, bits: usize) -> io::Result<Self> {
        let q = &model.config["quantization"][name];
        let keys = ["weight", "scales", "biases"].map(|s| format!("{name}.{s}"));
        let stride = WIDTH * bits / 8;
        if q["bits"] != bits
            || q["group_size"] != 64
            || q["mode"] != "affine"
            || model.shape(&keys[0], "U32")? != [VOCAB as u64, (stride / 4) as u64]
            || model.shape(&keys[1], "BF16")? != [VOCAB as u64, 32]
            || model.shape(&keys[2], "BF16")? != [VOCAB as u64, 32]
        {
            return Err(invalid());
        }
        Ok(Self { keys, stride })
    }

    fn read(&self, model: &Sharded, start: usize, count: usize, buf: &mut [u8]) -> io::Result<()> {
        if start >= VOCAB
            || count == 0
            || count > VOCAB - start
            || count > BATCH
            || buf.len() != count * (self.stride + 2 * PARAMS)
        {
            return Err(invalid());
        }
        let mut offset = 0;
        for (key, stride) in self.keys.iter().zip([self.stride, PARAMS, PARAMS]) {
            let end = offset + count * stride;
            model.read_range(key, (start * stride) as u64, &mut buf[offset..end])?;
            offset = end;
        }
        Ok(())
    }
}

fn unpack6([a, b, c]: [u8; 3]) -> [u8; 4] {
    [
        a & 63,
        (a >> 6) | ((b & 15) << 2),
        (b >> 4) | ((c & 3) << 4),
        c >> 2,
    ]
}

fn score(x: &[f32; WIDTH], codes: &[u8], scales: &[u8], biases: &[u8]) -> io::Result<f32> {
    let mut sum = 0.;
    for (g, group) in codes.as_chunks::<48>().0.iter().enumerate() {
        let scale = f64::from(bf16(&scales[2 * g..]));
        let bias = f64::from(bf16(&biases[2 * g..]));
        for (&packed, values) in group
            .as_chunks::<3>()
            .0
            .iter()
            .zip(x[g * 64..].as_chunks::<4>().0)
        {
            for (q, &v) in unpack6(packed).into_iter().zip(values) {
                sum += (f64::from(q) * scale + bias) * f64::from(v);
            }
        }
    }
    let value = sum as f32;
    value.is_finite().then_some(value).ok_or_else(invalid)
}

pub struct Vocabulary<'a> {
    model: &'a Sharded,
    input: Matrix,
    output: Matrix,
}

impl<'a> Vocabulary<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        let t = &model.config["text_config"];
        if model.model_type.as_deref() != Some("qwen4_moe")
            || t["vocab_size"] != VOCAB
            || t["hidden_size"] != WIDTH
            || t["tie_word_embeddings"] != false
        {
            return Err(invalid());
        }
        Ok(Self {
            model,
            input: Matrix::open(model, "language_model.model.embed_tokens", 8)?,
            output: Matrix::open(model, "language_model.lm_head", 6)?,
        })
    }

    pub fn embedding(&self, id: u32) -> io::Result<[f32; WIDTH]> {
        let mut buf = [0; WIDTH + 2 * PARAMS];
        self.input.read(self.model, id as usize, 1, &mut buf)?;
        let mut row = [0.; WIDTH];
        for (g, values) in row.as_chunks_mut::<64>().0.iter_mut().enumerate() {
            let scale = bf16(&buf[WIDTH + g * 2..]);
            let bias = bf16(&buf[WIDTH + PARAMS + g * 2..]);
            for (v, &code) in values.iter_mut().zip(&buf[g * 64..]) {
                *v = f32::from(code) * scale + bias;
                if !v.is_finite() {
                    return Err(invalid());
                }
            }
        }
        Ok(row)
    }

    fn greedy(&self, x: &[f32; WIDTH], check: &mut impl FnMut() -> io::Result<()>) -> io::Result<u32> {
        let bytes = self.output.stride + 2 * PARAMS;
        let mut buf = vec![0; BATCH * bytes];
        let mut best = (0, f32::NEG_INFINITY);
        for start in (0..VOCAB).step_by(BATCH) {
            check()?;
            let n = BATCH.min(VOCAB - start);
            self.output.read(self.model, start, n, &mut buf[..n * bytes])?;
            let (codes, rest) = buf.split_at(n * self.output.stride);
            let (scales, biases) = rest.split_at(n * PARAMS);
            for (i, row) in codes.chunks_exact(self.output.stride).enumerate() {
                let value = score(x, row, &scales[i * PARAMS..], &biases[i * PARAMS..])?;
                if value > best.1 {
                    best = ((start + i) as u32, value);
                }
            }
        }
        Ok(best.0)
    }
}

/// Retain the PLE layer for its row cache; stream the other layers one at a time.
pub struct TextGraph<'a> {
    vocab: Vocabulary<'a>,
    reader: Reader,
    ple_layer: Option<Layer<'a>>,
    expert_scratch: Vec<u8>,
    expert_loads: usize,
    states: Vec<LayerState>,
    kv_format: KvFormat,
    position: usize,
    limit: usize,
}

impl<'a> TextGraph<'a> {
    pub fn open(model: &'a Sharded, limit: usize) -> io::Result<Self> {
        Self::open_with_kv(model, limit, KvFormat::Fp32)
    }

    pub fn open_with_kv(model: &'a Sharded, limit: usize, kv_format: KvFormat) -> io::Result<Self> {
        let t = &model.config["text_config"];
        if !(1..=131072).contains(&limit)
            || limit as u64 > t["max_position_embeddings"].as_u64().ok_or_else(invalid)?
            || t["layer_types"].as_array().is_none_or(|types| types.len() != 40)
        {
            return Err(invalid());
        }
        let source = Source {
            model,
            prefix: "language_model.model".into(),
        };
        Ok(Self {
            vocab: Vocabulary::open(model)?,
            reader: Reader::open(&source, "hyper_connection_mixer")?,
            ple_layer: None,
            expert_scratch: Vec::new(),
            expert_loads: 0,
            states: Vec::with_capacity(40),
            kv_format,
            position: 0,
            limit,
        })
    }

    pub fn position(&self) -> usize {
        self.position
    }

    pub fn kv_bytes(&self) -> usize {
        self.states.iter().map(LayerState::kv_bytes).sum()
    }

    /// (routed selections, complete packed expert loads) in this sequence.
    pub fn expert_reads(&self) -> (usize, usize) {
        (self.position * 40 * 8, self.expert_loads)
    }

    pub fn reset(&mut self) {
        self.ple_layer = None;
        self.expert_loads = 0;
        self.states.clear();
        self.position = 0;
    }

    /// `predict=false` skips the vocabulary scan for non-final prompt tokens.
    /// An interrupted traversal discards the entire sequence, never a partial prefix.
    pub fn step(
        &mut self,
        id: u32,
        predict: bool,
        check: impl FnMut() -> io::Result<()>,
    ) -> io::Result<Option<u32>> {
        self.push(&[id], predict, check)
    }

    /// Validate the complete prefix before advancing any state. Only the last
    /// position of the final chunk can request the vocabulary projection.
    pub fn push(
        &mut self,
        ids: &[u32],
        predict: bool,
        mut check: impl FnMut() -> io::Result<()>,
    ) -> io::Result<Option<u32>> {
        if ids.is_empty()
            || ids.len() > self.limit - self.position
            || ids.iter().any(|&id| id as usize >= VOCAB)
        {
            return Err(invalid());
        }
        let result = chunks(ids, predict, |chunk, last| self.forward(chunk, last, &mut check));
        if result.is_err() {
            self.reset();
        } else {
            self.position += ids.len();
        }
        result
    }

    fn forward(
        &mut self,
        ids: &[u32],
        predict: bool,
        check: &mut impl FnMut() -> io::Result<()>,
    ) -> io::Result<Option<u32>> {
        let mut batch = Vec::with_capacity(ids.len());
        for &id in ids {
            check()?;
            batch.push(Streams::expand(&self.vocab.embedding(id)?).map_err(|_| invalid())?);
        }
        for index in 0..40 {
            check()?;
            let mut layer = match (index, &mut self.ple_layer) {
                (1, slot @ Some(_)) => slot.take().ok_or_else(invalid)?,
                _ => Layer::open_at(self.vocab.model, index)?,
            };
            if self.states.len() == index {
                self.states.push(layer.state_with_kv(self.kv_format));
            }
            self.expert_loads += layer.prefill(
                &mut self.states[index],
                ids,
                &mut batch,
                &mut self.expert_scratch,
                check,
            )?;
            if index == 1 {
                self.ple_layer = Some(layer);
            }
        }
        check()?;
        if !predict {
            return Ok(None);
        }
        let (mixed, _) = self.reader.mix(batch.last().ok_or_else(invalid)?)?;
        self.vocab
            .greedy(mixed.as_slice().try_into().map_err(|_| invalid())?, check)
            .map(Some)
    }
}

fn chunks(
    ids: &[u32],
    predict: bool,
    mut process: impl FnMut(&[u32], bool) -> io::Result<Option<u32>>,
) -> io::Result<Option<u32>> {
    let mut parts = ids.chunks(PREFILL).peekable();
    let mut output = None;
    while let Some(part) = parts.next() {
        let score = predict && parts.peek().is_none();
        output = process(part, score)?;
        if output.is_some() != score {
            return Err(invalid());
        }
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompt_boundaries_score_only_final_position_and_propagate_stop() {
        for n in [1, 15, 16, 17, 32, 33] {
            let ids: Vec<_> = (0..n).collect();
            let mut seen = Vec::new();
            let mut scores = Vec::new();
            let next = chunks(&ids, true, |part, score| {
                assert!(part.len() <= 16);
                seen.extend_from_slice(part);
                if score {
                    scores.push(seen.len());
                }
                Ok(score.then_some(42))
            })
            .unwrap();
            assert_eq!(seen, ids);
            assert_eq!(scores, [ids.len()]);
            assert_eq!(next, Some(42));
        }
        let mut visited = 0;
        let err = chunks(&[0; 48], false, |part, score| {
            assert!(!score);
            visited += part.len();
            if visited > 16 {
                return Err(io::ErrorKind::Interrupted.into());
            }
            Ok(None)
        })
        .unwrap_err();
        assert_eq!(visited, 32);
        assert_eq!(err.kind(), io::ErrorKind::Interrupted);
    }

    #[test]
    fn six_bit_cross_byte_lanes_and_signed_group_scales() {
        for shift in [0, 6, 12, 18] {
            for value in 0..64u32 {
                let [a, b, c, _] = (value << shift).to_le_bytes();
                let mut expected = [0; 4];
                expected[shift / 6] = value as u8;
                assert_eq!(unpack6([a, b, c]), expected);
            }
        }
        let mut x = [0.; WIDTH];
        x[63] = 2.;
        x[64] = 3.;
        let mut scales = [0; PARAMS];
        scales[..4].copy_from_slice(&[0x80, 0xbf, 0, 0x40]);
        assert_eq!(score(&x, &[255; 1536], &scales, &[0; PARAMS]).unwrap(), 252.);
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; reads three pairs of vocabulary rows"]
    fn local_mlx_vocabulary() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let vocab = Vocabulary::open(&model).unwrap();
        assert!(vocab.embedding(VOCAB as u32).is_err());
        for (id, l1, dot) in [
            (0, 6.487768650054932, -0.0012706255038210656),
            (95, 11.036202907562256, 0.00348307787135127),
            (248319, 15.026047706604004, 0.0034946211271744687),
        ] {
            let x = vocab.embedding(id).unwrap();
            assert_eq!(x.iter().map(|v| f64::from(v.abs())).sum::<f64>(), l1);
            let mut buf = [0; 1664];
            vocab.output.read(&model, id as usize, 1, &mut buf).unwrap();
            let y = score(&x, &buf[..1536], &buf[1536..1600], &buf[1600..]).unwrap();
            assert!((f64::from(y) - dot).abs() < 1e-9);
        }
        let mut graph = TextGraph::open(&model, 4096).unwrap();
        let mut checks = 0;
        let result = graph.step(95, true, || {
            checks += 1;
            if checks == 2 {
                return Err(io::Error::from(io::ErrorKind::Interrupted));
            }
            Ok(())
        });
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::Interrupted);
        assert_eq!(graph.position(), 0);
    }
}
