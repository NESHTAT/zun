//! CPU reference for individual text layers of the MLX Qwen4 checkpoint.
use super::{
    AttentionInput, Block, Connection, Projection, Sharded, Source, State, Streams, WIDTH, bf16, invalid, io,
    read_bf16,
};
use crate::qwen4::{delta, moe, sparse};

const HIDDEN: usize = 512;
const EXPERTS: usize = 256;

struct Bank<const N: usize> {
    keys: [String; 3],
    rows: usize,
}

struct Packed<'a, const N: usize> {
    codes: &'a [u8],
    scales: &'a [u8],
    biases: &'a [u8],
}

impl<const N: usize> Packed<'_, N> {
    fn apply(&self, x: &[f32; N]) -> io::Result<Vec<f32>> {
        Bank::multiply(x, self.codes, self.scales, self.biases)
    }
}

impl<const N: usize> Bank<N> {
    fn open(source: &Source<'_>, name: &str, rows: usize) -> io::Result<Self> {
        let base = source.key(&format!("mlp.switch_mlp.{name}_proj"));
        let model = source.model;
        let config = &model.config["quantization"];
        let q = config.get(&base).unwrap_or(config);
        let keys = ["weight", "scales", "biases"].map(|suffix| format!("{base}.{suffix}"));
        let shape = |cols: usize| [EXPERTS as u64, rows as u64, cols as u64];
        if q["bits"] != 4
            || q["group_size"] != 64
            || q["mode"] != "affine"
            || model.shape(&keys[0], "U32")? != shape(N / 8)
            || model.shape(&keys[1], "BF16")? != shape(N / 64)
            || model.shape(&keys[2], "BF16")? != shape(N / 64)
        {
            return Err(invalid());
        }
        Ok(Self { keys, rows })
    }

    fn load<'a>(
        &self,
        model: &Sharded,
        expert: usize,
        scratch: &'a mut Vec<u8>,
    ) -> io::Result<Packed<'a, N>> {
        if expert >= EXPERTS {
            return Err(invalid());
        }
        // All three matrices have the same element count. Reuse one buffer
        // across experts; multiply only after all three reads succeeded.
        let parameters = self.rows * (N / 32);
        let packed = self.rows * (N / 2);
        scratch.resize(packed + 2 * parameters, 0);
        self.read_into(model, expert, scratch)
    }

    fn read_into<'a>(
        &self,
        model: &Sharded,
        expert: usize,
        scratch: &'a mut [u8],
    ) -> io::Result<Packed<'a, N>> {
        let parameters = self.rows * (N / 32);
        let packed = self.rows * (N / 2);
        if expert >= EXPERTS || scratch.len() != packed + 2 * parameters {
            return Err(invalid());
        }
        let (codes, rest) = scratch.split_at_mut(packed);
        let (scales, biases) = rest.split_at_mut(parameters);
        for (key, dst) in self.keys.iter().zip([&mut *codes, &mut *scales, &mut *biases]) {
            model.read_range(key, (expert * dst.len()) as u64, dst)?;
        }
        Ok(Packed {
            codes,
            scales,
            biases,
        })
    }

    fn multiply(input: &[f32; N], codes: &[u8], scales: &[u8], biases: &[u8]) -> io::Result<Vec<f32>> {
        let mut output = Vec::with_capacity(codes.len() / (N / 2));
        for (r, row) in codes.chunks_exact(N / 2).enumerate() {
            let mut sum = 0.;
            for (g, group) in row.as_chunks::<32>().0.iter().enumerate() {
                let i = (r * (N / 64) + g) * 2;
                let scale = f64::from(bf16(&scales[i..]));
                let bias = f64::from(bf16(&biases[i..]));
                for (&pair, x) in group.iter().zip(input[g * 64..].as_chunks::<2>().0) {
                    sum += (f64::from(pair & 15) * scale + bias) * f64::from(x[0]);
                    sum += (f64::from(pair >> 4) * scale + bias) * f64::from(x[1]);
                }
            }
            if !(sum as f32).is_finite() {
                return Err(invalid());
            }
            output.push(sum as f32);
        }
        Ok(output)
    }
}

fn array<const N: usize>(v: &[f32]) -> io::Result<&[f32; N]> {
    v.try_into().map_err(|_| invalid())
}

fn activate(mut up: Vec<f32>, gate: Vec<f32>) -> io::Result<Vec<f32>> {
    if up.len() != HIDDEN || gate.len() != HIDDEN {
        return Err(invalid());
    }
    for (x, g) in up.iter_mut().zip(gate) {
        let g = f64::from(g);
        *x = (f64::from(*x) * g / (1. + (-g).exp())) as f32;
        if !x.is_finite() {
            return Err(invalid());
        }
    }
    Ok(up)
}

struct Experts {
    router: Vec<f32>,
    shared_gate: Projection,
    shared_up: Projection<WIDTH, 128>,
    shared_act: Projection<WIDTH, 128>,
    shared_down: Projection<HIDDEN, 128>,
    up: Bank<WIDTH>,
    act: Bank<WIDTH>,
    down: Bank<HIDDEN>,
}

struct Routed {
    input: AttentionInput,
    routing: moe::Routing,
    shared: Vec<f32>,
    rows: Vec<f32>,
}

// Each destination is a position and its original rank, not the bank's traversal order.
fn groups(selections: impl Iterator<Item = [usize; 8]>) -> Vec<Vec<(usize, usize)>> {
    let mut groups = vec![Vec::new(); EXPERTS];
    for (position, ids) in selections.enumerate() {
        for (rank, id) in ids.into_iter().enumerate() {
            groups[id].push((position, rank));
        }
    }
    groups
}

impl Experts {
    fn open(model: &Source<'_>) -> io::Result<Self> {
        Ok(Self {
            router: read_bf16(model, "mlp.gate.weight", &[256, 2048])?,
            shared_gate: Projection::open(model, "mlp.shared_expert_gate", 1)?,
            shared_up: Projection::open(model, "mlp.shared_expert.up_proj", HIDDEN)?,
            shared_act: Projection::open(model, "mlp.shared_expert.gate_proj", HIDDEN)?,
            shared_down: Projection::open(model, "mlp.shared_expert.down_proj", WIDTH)?,
            up: Bank::open(model, "up", HIDDEN)?,
            act: Bank::open(model, "gate", HIDDEN)?,
            down: Bank::open(model, "down", WIDTH)?,
        })
    }

    fn route(&self, input: AttentionInput) -> io::Result<Routed> {
        let x: &[f32; WIDTH] = array(&input.mixed)?;
        let mut scores = [0f64; EXPERTS];
        for (score, row) in scores.iter_mut().zip(self.router.as_chunks::<WIDTH>().0) {
            *score = row
                .iter()
                .zip(x)
                .map(|(&w, &v)| f64::from(w) * f64::from(v))
                .sum();
        }
        let g = self.shared_gate.apply(x)[0];
        if !g.is_finite() || scores.iter().any(|v| !v.is_finite()) {
            return Err(invalid());
        }
        let routing = moe::select(scores, g.into());
        let hidden = activate(self.shared_up.apply(x), self.shared_act.apply(x))?;
        let shared = self.shared_down.apply(array(&hidden)?);
        let rows = vec![0.; WIDTH * routing.selected.len()];
        Ok(Routed {
            input,
            routing,
            shared,
            rows,
        })
    }

    fn finish(
        &self,
        model: &Sharded,
        batch: &mut [Routed],
        scratch: &mut Vec<u8>,
        check: &mut impl FnMut() -> io::Result<()>,
    ) -> io::Result<usize> {
        let plan = groups(
            batch
                .iter()
                .map(|r| r.routing.selected.each_ref().map(|r| r.expert)),
        );
        let mut loads = 0;
        for (id, targets) in plan.iter().enumerate() {
            if targets.is_empty() {
                continue;
            }
            check()?;
            let mut hidden = Vec::with_capacity(targets.len());
            {
                let up = self.up.load(model, id, scratch)?;
                for &(pos, _) in targets {
                    check()?;
                    hidden.push(up.apply(array(&batch[pos].input.mixed)?)?);
                }
            }
            {
                let gate = self.act.load(model, id, scratch)?;
                for (row, &(pos, _)) in hidden.iter_mut().zip(targets) {
                    check()?;
                    *row = activate(std::mem::take(row), gate.apply(array(&batch[pos].input.mixed)?)?)?;
                }
            }
            let down = self.down.load(model, id, scratch)?;
            for (row, &(pos, rank)) in hidden.iter().zip(targets) {
                check()?;
                let result = down.apply(array(row)?)?;
                batch[pos].rows[rank * WIDTH..][..WIDTH].copy_from_slice(&result);
            }
            loads += 1;
        }
        for item in batch {
            let update = item
                .routing
                .mix(&item.rows, &item.shared)
                .map_err(|_| invalid())?;
            item.input
                .residual
                .inject(&update, &item.input.injection_logits)
                .map_err(|_| invalid())?;
        }
        Ok(loads)
    }
}

pub struct LayerState {
    index: usize,
    ple: Option<State>,
    memory: Memory,
}

enum Memory {
    Delta(delta::State),
    Sparse(Box<sparse::State>),
}

impl LayerState {
    pub(super) fn kv_bytes(&self) -> usize {
        match &self.memory {
            Memory::Delta(_) => 0,
            Memory::Sparse(state) => state.kv_bytes(),
        }
    }
}

pub struct Layer<'a> {
    model: &'a Sharded,
    index: usize,
    ple: Option<Block<'a>>,
    attention: Connection,
    mixer: Mixer,
    out: Projection<4096>,
    mlp: Connection,
    experts: Experts,
}

enum Mixer {
    Delta(Delta),
    Sparse(Sparse),
}

struct Delta {
    qkv: Projection,
    z: Projection,
    b: Projection,
    a: Projection,
    filter: Vec<f32>,
    log_rate: Vec<f32>,
    bias: Vec<f32>,
    scale: Vec<f32>,
}

struct Sparse {
    q: Projection,
    k: Projection,
    v: Projection,
    index: Projection,
    query: Vec<f32>,
    key: Vec<f32>,
    index_query: Vec<f32>,
    index_key: Vec<f32>,
}

impl From<sparse::Error> for io::Error {
    fn from(error: sparse::Error) -> Self {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("Qwen4 sparse attention: {error:?}"),
        )
    }
}

fn pack_sparse(q: &[f32], k: &[f32], v: &[f32], index: &[f32]) -> io::Result<Vec<f32>> {
    if (q.len(), k.len(), v.len(), index.len()) != (8192, 512, 512, 640) {
        return Err(invalid());
    }
    let mut input = Vec::with_capacity(sparse::INPUT);
    for head in q.as_chunks::<512>().0 {
        input.extend_from_slice(&head[..256]);
    }
    input.extend_from_slice(k);
    input.extend_from_slice(v);
    input.extend_from_slice(index);
    for head in q.as_chunks::<512>().0 {
        input.extend_from_slice(&head[256..]);
    }
    Ok(input)
}

impl Mixer {
    fn open(source: &Source<'_>, full: bool) -> io::Result<Self> {
        if !full {
            return Ok(Self::Delta(Delta {
                qkv: Projection::open(source, "linear_attn.in_proj_qkv", 8192)?,
                z: Projection::open(source, "linear_attn.in_proj_z", 4096)?,
                b: Projection::open(source, "linear_attn.in_proj_b", 32)?,
                a: Projection::open(source, "linear_attn.in_proj_a", 32)?,
                filter: read_bf16(source, "linear_attn.conv1d.weight", &[8192, 4, 1])?,
                log_rate: read_bf16(source, "linear_attn.A_log", &[32])?,
                bias: read_bf16(source, "linear_attn.dt_bias", &[32])?,
                scale: read_bf16(source, "linear_attn.norm.weight", &[128])?,
            }));
        }
        let t = &source.model.config["text_config"];
        let rope = &t["rope_parameters"];
        if t["num_attention_heads"] != 16
            || t["num_key_value_heads"] != 2
            || t["head_dim"] != 256
            || t["indexer_head_dim"] != 128
            || t["indexer_n_heads"] != 4
            || t["indexer_kv_heads"] != 1
            || t["indexer_compress_ratio"] != 4
            || t["indexer_budget"] != 2048
            || rope["rope_theta"].as_f64() != Some(10_000_000.)
            || rope["partial_rotary_factor"].as_f64() != Some(0.25)
            || rope["type"] != "default"
            || t["attention_bias"] != false
        {
            return Err(invalid());
        }
        Ok(Self::Sparse(Sparse {
            q: Projection::open(source, "self_attn.q_proj", 8192)?,
            k: Projection::open(source, "self_attn.k_proj", 512)?,
            v: Projection::open(source, "self_attn.v_proj", 512)?,
            index: Projection::open(source, "self_attn.indexer.index_qk_proj", 640)?,
            query: read_bf16(source, "self_attn.q_norm.weight", &[256])?,
            key: read_bf16(source, "self_attn.k_norm.weight", &[256])?,
            index_query: read_bf16(source, "self_attn.indexer.q_layernorm.weight", &[128])?,
            index_key: read_bf16(source, "self_attn.indexer.k_layernorm.weight", &[128])?,
        }))
    }

    fn step<T>(
        &self,
        memory: &mut Memory,
        x: &[f32; WIDTH],
        finish: impl FnOnce(&[f32; 4096]) -> io::Result<T>,
    ) -> io::Result<T> {
        match (self, memory) {
            (Self::Delta(d), Memory::Delta(state)) => {
                let mut input = d.qkv.apply(x);
                input.reserve_exact(delta::INPUT - input.len());
                input.extend(d.z.apply(x));
                input.extend(d.b.apply(x));
                input.extend(d.a.apply(x));
                let params = delta::Parameters {
                    filter: &d.filter,
                    log_rate: &d.log_rate,
                    time_bias: &d.bias,
                    scale: &d.scale,
                };
                let mut y = [0.; delta::OUTPUT];
                let next = state.preview(&input, &params, &mut y).map_err(|_| invalid())?;
                let result = finish(&y)?;
                *state = next;
                Ok(result)
            }
            (Self::Sparse(s), Memory::Sparse(state)) => {
                let input = pack_sparse(&s.q.apply(x), &s.k.apply(x), &s.v.apply(x), &s.index.apply(x))?;
                let params = sparse::Parameters {
                    query: &s.query,
                    key: &s.key,
                    index_query: &s.index_query,
                    index_key: &s.index_key,
                };
                state.step(&input, &params, |y| finish(array(y)?))
            }
            _ => Err(invalid()),
        }
    }
}

impl<'a> Layer<'a> {
    pub const ROUTED_BYTES: usize = 8 * 3 * 589824;
    pub const SHARED_BYTES: usize = 3 * 1081344;

    /// Fill a caller-owned Metal staging buffer in router rank order.
    /// On error the partially written buffer must not be submitted.
    pub fn pack_routed(
        &self,
        routing: &moe::Routing,
        dst: &mut [u8],
        mut check: impl FnMut() -> io::Result<()>,
    ) -> io::Result<[f32; 9]> {
        if dst.len() != Self::ROUTED_BYTES {
            return Err(invalid());
        }
        let gains = expert_gains(routing)?;
        for (route, bank) in routing.selected.iter().zip(dst.as_chunks_mut::<1769472>().0) {
            let [up, gate, down] = bank
                .as_chunks_mut::<589824>()
                .0
                .first_chunk_mut::<3>()
                .ok_or_else(invalid)?;
            check()?;
            self.experts.up.read_into(self.model, route.expert, up)?;
            check()?;
            self.experts.act.read_into(self.model, route.expert, gate)?;
            check()?;
            self.experts.down.read_into(self.model, route.expert, down)?;
        }
        Ok(gains)
    }

    /// Shared weights can be staged once per layer, independently of routing.
    pub fn pack_shared(&self, dst: &mut [u8]) -> io::Result<()> {
        if dst.len() != Self::SHARED_BYTES {
            return Err(invalid());
        }
        let source = Source::new(self.model, self.index);
        for (projection, bank) in ["up", "gate", "down"]
            .into_iter()
            .zip(dst.as_chunks_mut::<1081344>().0)
        {
            let (codes, rest) = bank.split_at_mut(WIDTH * HIDDEN);
            let (scales, biases) = rest.split_at_mut(WIDTH * HIDDEN / 64);
            for (field, bytes) in ["weight", "scales", "biases"]
                .into_iter()
                .zip([codes, scales, biases])
            {
                let key = source.key(&format!("mlp.shared_expert.{projection}_proj.{field}"));
                self.model.read_range(&key, 0, bytes)?;
            }
        }
        Ok(())
    }

    pub fn open(model: &'a Sharded) -> io::Result<Self> {
        Self::open_at(model, 1)
    }

    pub fn open_at(model: &'a Sharded, index: usize) -> io::Result<Self> {
        let t = &model.config["text_config"];
        let full = index % 4 == 3;
        let kind = if full {
            "full_attention"
        } else {
            "linear_attention"
        };
        if model.model_type.as_deref() != Some("qwen4_moe")
            || t["num_hidden_layers"] != 40
            || t["hidden_size"] != WIDTH
            || t["hc_count"] != 4
            || t["rms_norm_eps"].as_f64() != Some(1e-6)
            || t["ple_layer_ids"]
                .as_array()
                .is_none_or(|ids| ids.len() != 1 || ids[0] != 2)
            || index >= 40
            || t["layer_types"][index] != kind
            || t["output_gate_type"] != "sigmoid"
            || t["hidden_act"] != "silu"
            || t["linear_conv_kernel_dim"] != 4
            || t["linear_key_head_dim"] != 128
            || t["linear_value_head_dim"] != 128
            || t["linear_num_key_heads"] != 16
            || t["linear_num_value_heads"] != 32
            || t["num_experts"] != EXPERTS
            || t["num_experts_per_tok"] != 8
            || t["moe_intermediate_size"] != HIDDEN
            || t["shared_expert_intermediate_size"] != HIDDEN
        {
            return Err(invalid());
        }
        let ple = (index == 1).then(|| Block::open(model)).transpose()?;
        let model = &Source::new(model, index);
        Ok(Self {
            model: model.model,
            index,
            ple,
            attention: Connection::open(model, "attn_hyper_connection")?,
            mixer: Mixer::open(model, full)?,
            out: Projection::open(
                model,
                if full {
                    "self_attn.o_proj"
                } else {
                    "linear_attn.out_proj"
                },
                WIDTH,
            )?,
            mlp: Connection::open(model, "mlp_hyper_connection")?,
            experts: Experts::open(model)?,
        })
    }

    pub fn new_state(&self) -> LayerState {
        self.state_with_kv(sparse::KvFormat::Fp32)
    }

    pub(super) fn state_with_kv(&self, format: sparse::KvFormat) -> LayerState {
        LayerState {
            index: self.index,
            ple: self.ple.as_ref().map(|_| State::default()),
            memory: match &self.mixer {
                Mixer::Delta(_) => Memory::Delta(delta::State::default()),
                Mixer::Sparse(_) => Memory::Sparse(Box::new(sparse::State::with_format(format))),
            },
        }
    }

    /// No sequence state changes until all eight expert reads and both residual writes succeed.
    pub fn step(
        &mut self,
        state: &mut LayerState,
        token: u32,
        residual: &mut Streams,
    ) -> io::Result<moe::Routing> {
        let item = self.with_mixer(
            state,
            token,
            residual,
            &mut || Ok(()),
            |experts, model, mut item, check| {
                experts.finish(model, std::slice::from_mut(&mut item), &mut Vec::new(), check)?;
                Ok(item)
            },
        )?;
        *residual = item.input.residual;
        Ok(item.routing)
    }

    // Graph-only path. Mixer states advance chronologically before grouped MoE.
    // TextGraph discards the whole sequence on any error or cancellation.
    pub(super) fn prefill(
        &mut self,
        state: &mut LayerState,
        ids: &[u32],
        streams: &mut [Streams],
        scratch: &mut Vec<u8>,
        check: &mut impl FnMut() -> io::Result<()>,
    ) -> io::Result<usize> {
        if ids.len() != streams.len() || ids.is_empty() || ids.len() > super::PREFILL {
            return Err(invalid());
        }
        let mut batch = Vec::with_capacity(ids.len());
        for (&id, residual) in ids.iter().zip(streams.iter()) {
            check()?;
            batch.push(self.with_mixer(state, id, residual, check, |_, _, item, _| Ok(item))?);
        }
        let loads = self.experts.finish(self.model, &mut batch, scratch, check)?;
        for (dst, item) in streams.iter_mut().zip(batch) {
            *dst = item.input.residual;
        }
        Ok(loads)
    }

    fn with_mixer<F: FnMut() -> io::Result<()>>(
        &mut self,
        state: &mut LayerState,
        token: u32,
        residual: &Streams,
        check: &mut F,
        finish: impl FnOnce(&Experts, &Sharded, Routed, &mut F) -> io::Result<Routed>,
    ) -> io::Result<Routed> {
        if state.index != self.index
            || u64::from(token)
                >= self.model.config["text_config"]["vocab_size"]
                    .as_u64()
                    .ok_or_else(invalid)?
        {
            return Err(invalid());
        }
        let (input_streams, pending) = match (&mut self.ple, &mut state.ple) {
            (Some(block), Some(history)) => {
                let staged = block.prepare(history, token, residual)?;
                (staged.output, Some((history, staged.tokens, staged.input)))
            }
            (None, None) => (residual.clone(), None),
            _ => return Err(invalid()),
        };
        let mut attn = self.attention.read(input_streams)?;
        check()?;
        let x = array(&attn.mixed)?;
        let item = self.mixer.step(&mut state.memory, x, |y| {
            attn.residual
                .inject(&self.out.apply(y), &attn.injection_logits)
                .map_err(|_| invalid())?;
            let routed = self.experts.route(self.mlp.read(attn.residual)?)?;
            finish(&self.experts, self.model, routed, check)
        })?;
        if let Some((history, tokens, input)) = pending {
            history.commit(tokens, input.rows());
        }
        Ok(item)
    }
}

fn expert_gains(routing: &moe::Routing) -> io::Result<[f32; 9]> {
    let mut gains = [0.; 9];
    let mut seen = [false; EXPERTS];
    for (i, route) in routing.selected.iter().enumerate() {
        if route.expert >= EXPERTS || seen[route.expert] {
            return Err(invalid());
        }
        seen[route.expert] = true;
        gains[i] = route.weight;
    }
    gains[8] = routing.shared;
    if gains.iter().any(|g| !(0.0..=1.0).contains(g)) || (gains[..8].iter().sum::<f32>() - 1.).abs() >= 1e-5 {
        return Err(invalid());
    }
    Ok(gains)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn staging_rejects_bad_routes_before_io() {
        let mut r = moe::select([0.; 256], 0.);
        assert_eq!(
            expert_gains(&r).unwrap(),
            [0.125, 0.125, 0.125, 0.125, 0.125, 0.125, 0.125, 0.125, 0.5]
        );
        r.selected[7].expert = 0;
        assert!(expert_gains(&r).is_err());
        r.selected[7].expert = 256;
        assert!(expert_gains(&r).is_err());
        r.selected[7].expert = 255;
        r.shared = f32::NAN;
        assert!(expert_gains(&r).is_err());
        r.shared = 1.;
        r.selected[0].weight = 0.;
        assert!(expert_gains(&r).is_err());
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; packing only, no forward pass"]
    fn local_metal_staging() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let layer = Layer::open(&model).unwrap();
        let mut routing = moe::select([0.; 256], 0.);
        for (r, id) in routing
            .selected
            .iter_mut()
            .zip([209, 233, 144, 114, 180, 148, 145, 77])
        {
            r.expert = id;
        }
        let mut routed = vec![0; Layer::ROUTED_BYTES];
        let mut shared = vec![0; Layer::SHARED_BYTES];
        let err = layer
            .pack_routed(&routing, &mut routed, || Err(io::ErrorKind::Interrupted.into()))
            .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::Interrupted);
        assert!(routed.iter().all(|&b| b == 0));
        layer.pack_routed(&routing, &mut routed, || Ok(())).unwrap();
        layer.pack_shared(&mut shared).unwrap();
        // First and last bytes of each source tensor slice, independently read
        // from the seven-shard oQ4e checkpoint in [up, gate, down] order.
        let expected: [u64; 27] = [
            0x9947f13b42bd,
            0x8b76e43b62bd,
            0x674f013b5dbd,
            0x7d6c073c35bd,
            0xa99c403b8fbd,
            0x5599edbc643d,
            0xdd8b173bbfbd,
            0xa9c902bb823d,
            0x4762f63c63bd,
            0x793b143b94bd,
            0x84a6063c83bd,
            0x95850c3b8fbd,
            0x0de6e03c24bd,
            0x385cef3b32bd,
            0x7480d33c50bd,
            0x8c7a273bbabd,
            0x64fa30bcb13d,
            0x84420c3b8abd,
            0x683be33c5dbd,
            0x5759f83c6bbd,
            0x09c0cc3b4cbd,
            0x7795fd3c63bd,
            0x56abe83c44bd,
            0x486f1c3b3ebd,
            0x54a4ba392abd,
            0x794335b9a93d,
            0x9b3f033993bd,
        ];
        let matrices = routed.chunks(589824).chain(shared.chunks(1081344));
        for (i, (m, want)) in matrices.zip(expected).enumerate() {
            let codes = if i < 24 { 524288 } else { 1048576 };
            let bias = (m.len() + codes) / 2;
            let actual = u64::from_be_bytes([
                0,
                0,
                m[0],
                m[codes - 1],
                m[codes],
                m[bias - 1],
                m[bias],
                m[m.len() - 1],
            ]);
            assert_eq!(actual, want, "projection {i}");
        }
    }

    #[test]
    fn shared_experts_keep_original_ranks_across_tokens() {
        let routes = [
            [209, 233, 144, 114, 180, 148, 145, 77],
            [77, 145, 148, 180, 114, 144, 233, 209],
            [0, 1, 2, 3, 4, 5, 6, 255],
        ];
        let plan = groups(routes.into_iter());
        assert_eq!(plan.iter().filter(|v| !v.is_empty()).count(), 16);
        assert_eq!(plan[77], [(0, 7), (1, 0)]);
        let mut restored = [[usize::MAX; 8]; 3];
        for (expert, positions) in plan.iter().enumerate() {
            for &(pos, rank) in positions {
                assert_eq!(restored[pos][rank], usize::MAX);
                restored[pos][rank] = expert;
            }
        }
        assert_eq!(restored, routes);
    }

    #[test]
    fn sparse_gates_follow_all_index_heads() {
        let q: Vec<_> = (0..8192).map(|i| i as f32).collect();
        let data = pack_sparse(&q, &[-1.; 512], &[-2.; 512], &[-3.; 640]).unwrap();
        assert_eq!(data.len(), sparse::INPUT);
        for i in 0..16 {
            assert_eq!(&data[256 * i..256 * i + 256], &q[512 * i..512 * i + 256]);
            let start = sparse::INPUT - 4096 + 256 * i;
            assert_eq!(&data[start..start + 256], &q[512 * i + 256..512 * i + 512]);
        }
        assert_eq!(
            [data[4096], data[4608], data[5120], data[5759]],
            [-1., -2., -3., -3.]
        );
        assert!(pack_sparse(&q[1..], &[-1.; 512], &[-2.; 512], &[-3.; 640]).is_err());
    }

    #[test]
    fn packed_expert_keeps_signed_scales_and_row_boundaries() {
        let mut input = [0.; 128];
        input[0] = 2.;
        input[1] = -1.;
        input[64] = 3.;
        let mut codes = [0; 128];
        codes[0] = 0xf1;
        codes[32] = 2;
        codes[64] = 0x13;
        let scales = [0xbf80u16, 0x4000, 0x3f80, 0].map(u16::to_le_bytes);
        let mut biases = [0u16, 0x3f80, 0, 0xbf80].map(u16::to_le_bytes);
        let run = |b: &[u8]| Bank::multiply(&input, &codes, scales.as_flattened(), b);
        assert_eq!(run(biases.as_flattened()).unwrap(), [28., 2.]);
        biases[3] = 0x7fc0u16.to_le_bytes();
        assert!(run(biases.as_flattened()).is_err());
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; isolated sparse layer with synthetic input"]
    fn local_sparse_moe() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        assert!(Layer::open_at(&model, 40).is_err());
        let mut layer = Layer::open_at(&model, 39).unwrap();
        let mut state = layer.new_state();
        assert!(state.ple.is_none());
        let mut streams = Streams::expand(&std::array::from_fn::<_, WIDTH, _>(|i| {
            ((i % 31) as f32 - 15.) / 32.
        }))
        .unwrap();
        let original = streams.clone();
        let key = std::mem::take(&mut layer.experts.down.keys[2]);
        assert!(layer.step(&mut state, 0, &mut streams).is_err());
        assert_eq!(streams.rows(), original.rows());
        let Memory::Sparse(cache) = &state.memory else {
            panic!()
        };
        assert_eq!(cache.positions(), 0);
        layer.experts.down.keys[2] = key;
        let route = layer.step(&mut state, 0, &mut streams).unwrap();
        let Memory::Sparse(cache) = &state.memory else {
            panic!()
        };
        assert_eq!(cache.positions(), 1);
        assert_ne!(streams.rows(), original.rows());
        let mut pair = [original.clone(), original];
        let mut grouped = layer.new_state();
        let mut scratch = Vec::new();
        let loads = layer
            .prefill(&mut grouped, &[0, 0], &mut pair, &mut scratch, &mut || Ok(()))
            .unwrap();
        assert_eq!(loads, 8);
        assert_eq!(scratch.len(), 576 * 1024);
        assert_eq!(pair[0].rows(), streams.rows());
        assert_eq!(pair[1].rows(), streams.rows());
        let Memory::Sparse(cache) = &grouped.memory else {
            panic!()
        };
        assert_eq!(cache.positions(), 2);
        println!("repeated sparse input: 16 selections, {loads} expert loads");
        println!(
            "layer 39 selected {:?}, L1={}",
            route.selected.map(|r| r.expert),
            streams.rows().iter().map(|x| f64::from(x.abs())).sum::<f64>()
        );
    }

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; isolated layer with synthetic input"]
    fn local_ple_delta_moe() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let model = Sharded::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap()).unwrap();
        let mut layer = Layer::open(&model).unwrap();
        let mut state = layer.new_state();
        let mut streams = Streams::expand(&std::array::from_fn::<_, WIDTH, _>(|i| {
            ((i % 97) as f32 - 48.) / 64.
        }))
        .unwrap();
        let original = streams.clone();
        let key = std::mem::take(&mut layer.experts.down.keys[2]);
        assert!(layer.step(&mut state, 0, &mut streams).is_err());
        assert_eq!(streams.rows(), original.rows());
        assert_eq!(state.ple.as_ref().unwrap().oldest, 0);
        let Memory::Delta(delta) = &state.memory else {
            panic!()
        };
        let (matrix, history) = delta.buffers();
        assert!(matrix.iter().chain(history).all(|&x| x == 0.));
        layer.experts.down.keys[2] = key;
        let route = layer.step(&mut state, 0, &mut streams).unwrap();
        assert_eq!(state.ple.as_ref().unwrap().oldest, 1);
        assert_ne!(streams.rows(), original.rows());
        let Memory::Delta(delta) = &state.memory else {
            panic!()
        };
        assert!(delta.buffers().0.iter().any(|&v| v != 0.));
        let ids = route.selected.map(|r| r.expert);
        assert_eq!(
            ids.into_iter().collect::<std::collections::BTreeSet<_>>().len(),
            8
        );
        println!(
            "layer 1 selected {ids:?}, L1={}",
            streams.rows().iter().map(|x| f64::from(x.abs())).sum::<f64>()
        );
    }
}
