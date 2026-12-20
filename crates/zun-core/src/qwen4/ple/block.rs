//! Single-token CPU reference through layer 1's attention reader (zero-based).
use super::{History, Sharded, Table, bf16, invalid};
use crate::qwen4::residual::Streams;
use std::io;
mod graph;
mod mixer;
pub use graph::{PREFILL, TextGraph, Vocabulary};
pub use mixer::{Layer, LayerState};

struct Source<'a> {
    model: &'a Sharded,
    prefix: String,
}

impl<'a> Source<'a> {
    fn new(model: &'a Sharded, index: usize) -> Self {
        Self {
            model,
            prefix: format!("language_model.model.layers.{index}"),
        }
    }

    fn key(&self, suffix: &str) -> String {
        format!("{}.{suffix}", self.prefix)
    }
}
const WIDTH: usize = 2048;
const CHANNELS: usize = WIDTH * 4;
const WINDOW: usize = 9;

fn read_bf16(source: &Source<'_>, key: &str, shape: &[u64]) -> io::Result<Vec<f32>> {
    let name = source.key(key);
    if source.model.shape(&name, "BF16")? != shape {
        return Err(invalid());
    }
    let mut raw = vec![0; 2 * shape.iter().product::<u64>() as usize];
    source.model.read_range(&name, 0, &mut raw)?;
    let values: Vec<_> = raw.as_chunks::<2>().0.iter().map(|word| bf16(word)).collect();
    if values.iter().any(|v| !v.is_finite()) {
        return Err(invalid());
    }
    Ok(values)
}

struct Projection<const N: usize = WIDTH, const GROUP: usize = 64> {
    codes: Vec<u8>,
    scales: Vec<f32>,
    biases: Vec<f32>,
}

impl<const N: usize, const GROUP: usize> Projection<N, GROUP> {
    fn open(model: &Source<'_>, key: &str, rows: usize) -> io::Result<Self> {
        let q = &model.model.config["quantization"][model.key(key)];
        let name = model.key(&format!("{key}.weight"));
        if q["bits"] != 8
            || q["group_size"] != GROUP
            || q["mode"] != "affine"
            || model.model.shape(&name, "U32")? != [rows as u64, (N / 4) as u64]
        {
            return Err(invalid());
        }
        let shape = [rows as u64, (N / GROUP) as u64];
        let mut codes = vec![0; rows * N];
        model.model.read_range(&name, 0, &mut codes)?;
        Ok(Self {
            codes,
            scales: read_bf16(model, &format!("{key}.scales"), &shape)?,
            biases: read_bf16(model, &format!("{key}.biases"), &shape)?,
        })
    }

    fn apply(&self, input: &[f32; N]) -> Vec<f32> {
        self.codes
            .as_chunks::<N>()
            .0
            .iter()
            .enumerate()
            .map(|(r, row)| {
                let mut sum = 0.;
                for (g, codes) in row.as_chunks::<GROUP>().0.iter().enumerate() {
                    let scale = f64::from(self.scales[r * (N / GROUP) + g]);
                    let bias = f64::from(self.biases[r * (N / GROUP) + g]);
                    for (&code, &x) in codes.iter().zip(&input[g * GROUP..]) {
                        sum += (f64::from(code) * scale + bias) * f64::from(x);
                    }
                }
                sum as f32
            })
            .collect()
    }
}

pub struct State {
    tokens: History,
    ring: Vec<f32>,
    oldest: usize,
}

impl Default for State {
    fn default() -> Self {
        Self {
            tokens: History::default(),
            ring: vec![0.; WINDOW * CHANNELS],
            oldest: 0,
        }
    }
}

struct Pending {
    tokens: History,
    input: Streams,
    output: Streams,
}

impl State {
    fn inject(
        &self,
        tokens: History,
        residual: &Streams,
        gated: &Streams,
        norm: &[f32],
        kernel: &[f32],
    ) -> io::Result<Pending> {
        let input = gated.normalized(norm).map_err(|_| invalid())?;
        let mut output = residual.rows().to_vec();
        for (i, (out, taps)) in output.iter_mut().zip(kernel.as_chunks::<4>().0).enumerate() {
            let activation = self.convolve(i, input.rows()[i], taps);
            *out += gated.rows()[i] + activation as f32;
        }
        let result = Streams::from_rows(output).map_err(|_| invalid())?;
        Ok(Pending {
            tokens,
            input,
            output: result,
        })
    }

    fn convolve(&self, channel: usize, current: f32, kernel: &[f32]) -> f64 {
        let mut sum = f64::from(current) * f64::from(kernel[3]);
        for (tap, &weight) in kernel[..3].iter().enumerate() {
            let slot = (self.oldest + 3 * tap) % WINDOW;
            sum += f64::from(self.ring[slot * CHANNELS + channel]) * f64::from(weight);
        }
        sum / (1. + (-sum).exp())
    }

    fn commit(&mut self, tokens: History, input: &[f32]) {
        let start = self.oldest * CHANNELS;
        self.ring[start..start + CHANNELS].copy_from_slice(input);
        self.oldest = (self.oldest + 1) % WINDOW;
        self.tokens = tokens;
    }
}

fn gate(key: &[f32], query: &[f32]) -> f64 {
    let dot = key
        .iter()
        .zip(query)
        .map(|(&k, &q)| f64::from(k) * f64::from(q))
        .sum::<f64>()
        / (WIDTH as f64).sqrt();
    if dot == 0. {
        return 0.5;
    }
    let score = dot.signum() * dot.abs().max(1e-6).sqrt();
    1. / (1. + (-score).exp())
}

pub struct Block<'a> {
    table: Table<'a>,
    key: Projection,
    value: Projection,
    key_norm: Vec<f32>,
    query_norm: Vec<f32>,
    conv_norm: Vec<f32>,
    kernel: Vec<f32>,
}

impl<'a> Block<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        let t = &model.config["text_config"];
        if t["hidden_size"] != WIDTH
            || t["hc_count"] != 4
            || t["ple_conv_kernel_size"] != 4
            || t["rms_norm_eps"].as_f64() != Some(1e-6)
            || t["ple_layer_ids"]
                .as_array()
                .is_none_or(|ids| ids.len() != 1 || ids[0] != 2)
        {
            return Err(invalid());
        }
        let table = Table::open(model)?;
        let model = &Source::new(model, 1);
        let norm = |key| read_bf16(model, &format!("ple.{key}"), &[CHANNELS as u64]);
        Ok(Self {
            table,
            key: Projection::open(model, "ple.key_proj", CHANNELS)?,
            value: Projection::open(model, "ple.value_proj", WIDTH)?,
            key_norm: norm("norm_key.weight")?,
            query_norm: norm("norm_query.weight")?,
            conv_norm: norm("norm_conv.weight")?,
            kernel: read_bf16(model, "ple.conv1d.weight", &[CHANNELS as u64, 4, 1])?,
        })
    }

    pub fn step(&mut self, state: &mut State, token: u32, residual: &Streams) -> io::Result<Streams> {
        let pending = self.prepare(state, token, residual)?;
        state.commit(pending.tokens, pending.input.rows());
        Ok(pending.output)
    }

    fn prepare(&mut self, state: &State, token: u32, residual: &Streams) -> io::Result<Pending> {
        let mut tokens = state.tokens;
        let embedding = self.table.step(&mut tokens, token)?;
        let keys = Streams::from_rows(self.key.apply(&embedding))
            .and_then(|k| k.normalized(&self.key_norm))
            .map_err(|_| invalid())?;
        let queries = residual.normalized(&self.query_norm).map_err(|_| invalid())?;
        let values = self.value.apply(&embedding);
        let mut gated = Vec::with_capacity(CHANNELS);
        for (key, query) in keys
            .rows()
            .as_chunks::<WIDTH>()
            .0
            .iter()
            .zip(queries.rows().as_chunks::<WIDTH>().0)
        {
            let factor = gate(key, query);
            gated.extend(values.iter().map(|&v| (factor * f64::from(v)) as f32));
        }
        let gated = Streams::from_rows(gated).map_err(|_| invalid())?;
        state.inject(tokens, residual, &gated, &self.conv_norm, &self.kernel)
    }
}

/// The mixer consumes `mixed`; its result is written back using the raw gate logits.
pub struct AttentionInput {
    pub mixed: Vec<f32>,
    pub residual: Streams,
    pub injection_logits: [f32; 4],
}

pub struct AttentionEntry<'a> {
    block: Block<'a>,
    connection: Connection,
}

struct Connection {
    reader: Reader,
    inject: Projection<CHANNELS>,
}

struct Reader {
    norm: Vec<f32>,
    down: Projection<CHANNELS>,
    up: Projection<256>,
}

impl Reader {
    fn open(model: &Source<'_>, name: &str) -> io::Result<Self> {
        if model.model.config["text_config"]["hc_lowrank"] != 256 {
            return Err(invalid());
        }
        Ok(Self {
            norm: read_bf16(model, &format!("{name}.hc_norm.weight"), &[CHANNELS as u64])?,
            down: Projection::open(model, &format!("{name}.input_mix_weight_down"), 256)?,
            up: Projection::open(model, &format!("{name}.input_mix_weight_up"), CHANNELS)?,
        })
    }

    fn mix(&self, residual: &Streams) -> io::Result<(Vec<f32>, Streams)> {
        let norm = residual.normalized(&self.norm).map_err(|_| invalid())?;
        let rows = norm.rows().try_into().map_err(|_| invalid())?;
        let mut low = self.down.apply(rows);
        crate::qwen4::residual::activate(&mut low).map_err(|_| invalid())?;
        let logits = self.up.apply(low.as_slice().try_into().map_err(|_| invalid())?);
        let mixed = norm.read(&logits).map_err(|_| invalid())?;
        Ok((mixed, norm))
    }
}

impl Connection {
    fn open(model: &Source<'_>, name: &str) -> io::Result<Self> {
        Ok(Self {
            reader: Reader::open(model, name)?,
            inject: Projection::open(model, &format!("{name}.block_inject_weight"), 4)?,
        })
    }

    fn read(&self, residual: Streams) -> io::Result<AttentionInput> {
        let (mixed, norm) = self.reader.mix(&residual)?;
        let rows = norm.rows().try_into().map_err(|_| invalid())?;
        let injection_logits: [f32; 4] = self.inject.apply(rows).try_into().map_err(|_| invalid())?;
        if injection_logits.iter().any(|v| !v.is_finite()) {
            return Err(invalid());
        }
        Ok(AttentionInput {
            mixed,
            residual,
            injection_logits,
        })
    }
}

impl<'a> AttentionEntry<'a> {
    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        Ok(Self {
            block: Block::open(model)?,
            connection: Connection::open(&Source::new(model, 1), "attn_hyper_connection")?,
        })
    }

    pub fn step(&mut self, state: &mut State, token: u32, residual: &Streams) -> io::Result<AttentionInput> {
        let pending = self.block.prepare(state, token, residual)?;
        let result = self.connection.read(pending.output)?;
        state.commit(pending.tokens, pending.input.rows());
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wide_projection_keeps_last_group_separate_from_next_row() {
        let mut projection = Projection::<CHANNELS> {
            codes: vec![0; 2 * CHANNELS],
            scales: vec![0.; 256],
            biases: vec![0.; 256],
        };
        projection.codes[CHANNELS - 1] = 9;
        projection.scales[127] = -0.5;
        projection.biases[128] = 3.;
        let mut input = [0.; CHANNELS];
        input[0] = 2.;
        input[CHANNELS - 1] = 4.;
        assert_eq!(projection.apply(&input), [-18., 6.]);
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR to the local MLX oQ4e bundle"]
    fn local_ple_attention_entry() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let mut entry = AttentionEntry::open(&model).unwrap();
        let mut state = State::default();
        let input =
            Streams::from_rows((0..CHANNELS).map(|i| ((i % 97) as f32 - 48.) / 64.).collect()).unwrap();
        let last = entry.connection.inject.biases.len() - 1;
        let saved = entry.connection.inject.biases[last];
        entry.connection.inject.biases[last] = f32::NAN;
        assert!(entry.step(&mut state, 0, &input).is_err());
        assert_eq!(state.tokens, History::default());
        assert_eq!(state.oldest, 0);
        assert!(state.ring.iter().all(|&x| x == 0.));
        entry.connection.inject.biases[last] = saved;
        let result = entry.step(&mut state, 0, &input).unwrap();
        assert_eq!(entry.block.table.stats(), (16, 16));
        assert_eq!(state.oldest, 1);
        assert_eq!(state.tokens.recent, [Some(0), None]);
        assert_eq!(result.mixed.len(), WIDTH);
        assert!(result.mixed.iter().all(|x| x.is_finite()));
        assert_ne!(result.residual.rows(), input.rows());
        let norm = |v: &[f32]| v.iter().map(|x| f64::from(x.abs())).sum::<f64>();
        println!(
            "PLE residual L1={}, mixed L1={}, logits={:?}",
            norm(result.residual.rows()),
            norm(&result.mixed),
            result.injection_logits
        );
    }

    #[test]
    fn late_overflow_does_not_advance_history() {
        let mut state = State::default();
        let mut rows = vec![1.; CHANNELS];
        rows[CHANNELS - 1] = f32::MAX;
        let residual = Streams::from_rows(rows).unwrap();
        let tokens = History {
            recent: [Some(7), None],
        };
        let norm = vec![0.; CHANNELS];
        let kernel = vec![0.; CHANNELS * 4];
        assert!(
            state
                .inject(tokens, &residual, &residual, &norm, &kernel)
                .is_err()
        );
        assert_eq!(state.tokens, History::default());
        assert_eq!(state.oldest, 0);
        assert!(state.ring.iter().all(|&x| x == 0.));
        let valid = Streams::expand(&[1.; WIDTH]).unwrap();
        let pending = state.inject(tokens, &valid, &valid, &norm, &kernel).unwrap();
        assert!(pending.output.rows().iter().all(|&x| x == 2.));
        assert_eq!(state.oldest, 0);
        state.commit(pending.tokens, pending.input.rows());
        assert_eq!(state.tokens, tokens);
        assert_eq!(state.oldest, 1);
    }

    #[test]
    fn dilation_wraps_without_mixing_channels() {
        let mut state = State::default();
        let mut input = vec![0.; CHANNELS];
        for step in 1..=12 {
            input[3] = step as f32;
            state.commit(History::default(), &input);
        }
        let kernel = [1., 2., 3., 4.];
        let sum = 4. + 2. * 7. + 3. * 10. + 4. * 13.;
        assert_eq!(state.convolve(3, 13., &kernel), sum / (1. + f64::exp(-sum)));
        assert_eq!(state.convolve(4, 0., &kernel), 0.);
    }

    #[test]
    fn signed_gate_and_affine_group_boundaries() {
        assert_eq!(gate(&[1., -1.], &[1., 1.]), 0.5);
        let g = gate(&[1.], &[2.]);
        assert!(g > 0.5 && (g + gate(&[1.], &[-2.]) - 1.).abs() < 1e-14);
        let mut proj: Projection = Projection {
            codes: vec![255; WIDTH],
            scales: vec![-0.5; 32],
            biases: vec![1.; 32],
        };
        proj.biases[1] = 2.;
        let mut x = [0.; WIDTH];
        x[63] = 1.;
        x[64] = -1.;
        assert_eq!(proj.apply(&x), [-1.]);
    }
}
