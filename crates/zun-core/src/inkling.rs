//! Inkling Mini token transforms and attention projection views.

pub mod embedding;
pub mod schedule;

/// One rank-64 gate for a Q, K, V or MLP read on a repeated pass.
pub struct MessageGate<'a> {
    pub query: &'a [f32; 2304],
    pub hidden: &'a [u16],
    pub message: &'a [u16],
    pub forget_gain: &'a [f32],
}

impl MessageGate<'_> {
    pub fn blend(&self, input: &[f32; 2304], previous: &[[f32; 2304]; 2]) -> Option<[f32; 2304]> {
        if self.hidden.len() != 64 * 2304
            || self.message.len() != 64 * 2304
            || self.forget_gain.len() != 2 * 2304 * 64
        {
            return None;
        }
        let message = residual_read(&[&previous[0], &previous[1]], self.query)?;
        let mut low = [0f64; 64];
        for (src, matrix) in [(input, self.hidden), (&message, self.message)] {
            let mut norm = [0.; 2304];
            crate::backend::cpu::rms_norm(src, 2304, None, 1e-6, &mut norm).ok()?;
            for (dst, row) in low.iter_mut().zip(matrix.as_chunks::<2304>().0) {
                for (&w, &x) in row.iter().zip(&norm) {
                    *dst += f64::from(f32::from_bits(u32::from(w) << 16)) * f64::from(x);
                }
            }
        }
        let rows = self.forget_gain.as_chunks::<64>().0;
        let coeff = |i: usize| {
            rows[i]
                .iter()
                .zip(&low)
                .map(|(&w, &x)| f64::from(w) * x)
                .sum::<f64>()
                .tanh()
        };
        Some(std::array::from_fn(|i| {
            ((1. - coeff(i)) * f64::from(input[i]) + coeff(2304 + i) * f64::from(message[i])) as f32
        }))
    }
}

/// Read a residual stream without modifying its completed or running blocks.
/// The checkpoint query is already scaled. Both scores and values use RMS units.
pub fn residual_read(sources: &[&[f32; 2304]], query: &[f32; 2304]) -> Option<[f32; 2304]> {
    if sources.is_empty() {
        return None;
    }
    let mut scores = Vec::with_capacity(sources.len());
    for &source in sources {
        let energy = source.iter().map(|&v| f64::from(v).powi(2)).sum::<f64>();
        let inv = (energy / 2304. + 1e-6).sqrt().recip();
        let dot = source
            .iter()
            .zip(query)
            .map(|(&x, &q)| f64::from(x) * f64::from(q))
            .sum::<f64>();
        if !(dot * inv).is_finite() {
            return None;
        }
        scores.push((dot * inv, inv));
    }
    let peak = scores.iter().map(|s| s.0).fold(f64::NEG_INFINITY, f64::max);
    let mut sum = 0.;
    let mut mixed = [0f64; 2304];
    for (&source, (score, inv)) in sources.iter().zip(scores) {
        let weight = (score - peak).exp();
        sum += weight;
        for (dst, &v) in mixed.iter_mut().zip(source) {
            *dst += weight * inv * f64::from(v);
        }
    }
    Some(mixed.map(|v| (v / sum) as f32))
}

#[test]
fn residual_reads_normalized_sources_and_stays_stable() {
    let a = [2.; 2304];
    let b = [-8.; 2304];
    let mut q = [0.; 2304];
    assert!(residual_read(&[], &q).is_none());
    assert!(residual_read(&[&a, &b], &q).unwrap()[0].abs() < 1e-6);
    q[0] = 1000.;
    assert!((residual_read(&[&a, &b], &q).unwrap()[0] - 1.).abs() < 1e-6);
}

/// Inkling Mini's fused projection stores up channels before gate channels.
/// The gate cap applies to the multiplier, not to the sigmoid argument.
pub fn expert_activation(projected: &[f32; 2304], hidden: &mut [f32; 1152]) {
    let (up, gate) = projected.split_at(1152);
    for ((dst, &u), &g) in hidden.iter_mut().zip(up).zip(gate) {
        let g = f64::from(g);
        let bounded = 25. * (f64::from(u) / 25.).tanh();
        *dst = (bounded * 4. * (g / 4.).tanh() / (1. + (-g).exp())) as f32;
    }
}

/// Rows follow router rank, not the physical expert index.
pub fn mix_experts(rows: &[[f32; 2304]; 8], weights: &[f32; 8], output: &mut [f32; 2304]) {
    for (i, dst) in output.iter_mut().enumerate() {
        *dst = rows
            .iter()
            .zip(weights)
            .map(|(row, &w)| f64::from(row[i]) * f64::from(w))
            .sum::<f64>() as f32;
    }
}

#[test]
fn expert_caps_and_signed_mix() {
    let mut x = [1000.; 2304];
    x[1153] = -1000.;
    x[1154] = 0.;
    let mut hidden = [0.; 1152];
    expert_activation(&x, &mut hidden);
    assert_eq!(hidden[..3], [100., 0., 0.]);
    let mut rows = [[0.; 2304]; 8];
    rows[0][2303] = -2.;
    rows[7][2303] = 3.;
    mix_experts(&rows, &[0.5, 0., 0., 0., 0., 0., 0., 2.], &mut x);
    assert_eq!(x[2303], 5.);
}

/// Prepare post-convolution K/V and the raw query, one 128-channel head at a time.
pub fn normalize_heads(query: &mut [f32; 3072], key: &mut [f32; 1024], value: &mut [f32; 1024]) {
    for (data, limit) in [
        (query.as_mut_slice(), Some(2.)),
        (key.as_mut_slice(), Some(512_f64.sqrt())),
        (value.as_mut_slice(), None),
    ] {
        for head in data.as_chunks_mut::<128>().0 {
            let power = head.iter().map(|&v| f64::from(v).powi(2)).sum::<f64>();
            let scale = match limit {
                Some(cap) => (cap / (power.sqrt() + 1e-6)).min(1.),
                None => (power / 128. + 1e-6).sqrt().recip(),
            };
            for x in head {
                *x = (f64::from(*x) * scale) as f32;
            }
        }
    }
}

pub fn gate_output(output: &mut [f32; 3072], gate: &[f32; 3072]) {
    for (x, &g) in output.iter_mut().zip(gate) {
        *x = (f64::from(*x) / (1. + (-f64::from(g)).exp())) as f32;
    }
}

#[test]
fn clipping_is_head_local_and_gate_saturates() {
    let mut q = [0.; 3072];
    q[0] = 4.;
    q[128] = 1.;
    let mut k = [4.; 1024];
    let mut v = [0.; 1024];
    v[128..256].fill(-3.);
    normalize_heads(&mut q, &mut k, &mut v);
    assert!((q[0] - 2.).abs() < 1e-6 && q[128] == 1.);
    assert!((k[0] - 2.).abs() < 1e-6);
    assert!(v[0] == 0. && (v[128] + 1.).abs() < 1e-6);
    let mut gate = [0.; 3072];
    gate[0] = -1000.;
    gate[1] = 1000.;
    q.fill(2.);
    gate_output(&mut q, &gate);
    assert_eq!(q[..3], [0., 2., 1.]);
}

pub struct KvInput<'a> {
    pub states: &'a [f32; 1024],
    pub taps: Option<&'a [f32; 32]>,
}

pub struct AttentionInput<'a> {
    pub query: &'a [f32; 3072],
    pub gate: &'a [f32; 3072],
    pub relative: &'a [f32; 384],
    pub sinks: &'a [f32; 24],
    pub key: KvInput<'a>,
    pub value: KvInput<'a>,
}

impl<'a> AttentionInput<'a> {
    /// Local layers carry both state vectors at the end of one projection.
    pub fn local(row: &'a [f32]) -> Option<Self> {
        let (shared, tail) = row.split_at_checked(6552)?;
        let (key, value) = tail.split_first_chunk::<1024>()?;
        Self::assemble(
            shared,
            KvInput {
                states: key,
                taps: None,
            },
            KvInput {
                states: value.try_into().ok()?,
                taps: None,
            },
        )
    }

    /// Full layers supply separate K and V after their inverse basis transforms.
    pub fn full(row: &'a [f32], key: &'a [f32], value: &'a [f32]) -> Option<Self> {
        fn unpack(data: &[f32]) -> Option<KvInput<'_>> {
            let (states, taps) = data.split_first_chunk::<1024>()?;
            Some(KvInput {
                states,
                taps: Some(taps.try_into().ok()?),
            })
        }
        Self::assemble(row, unpack(key)?, unpack(value)?)
    }

    fn assemble(row: &'a [f32], key: KvInput<'a>, value: KvInput<'a>) -> Option<Self> {
        let (query, rest) = row.split_first_chunk()?;
        let (gate, rest) = rest.split_first_chunk()?;
        let (relative, sinks) = rest.split_first_chunk()?;
        Some(Self {
            query,
            gate,
            relative,
            sinks: sinks.try_into().ok()?,
            key,
            value,
        })
    }
}

#[test]
fn projection_boundaries_and_incompatible_layouts() {
    let data: Vec<_> = (0..8600).map(|i| i as f32).collect();
    let local = AttentionInput::local(&data).unwrap();
    assert_eq!(
        [
            local.query[3071],
            local.gate[0],
            local.relative[0],
            local.sinks[0],
            local.key.states[0],
            local.value.states[0]
        ],
        [3071., 3072., 6144., 6528., 6552., 7576.]
    );
    assert!(local.key.taps.is_none() && local.value.taps.is_none());
    let k = &data[..1056];
    let v = &data[1056..2112];
    let shared = &data[..6552];
    let full = AttentionInput::full(shared, k, v).unwrap();
    assert_eq!(full.key.taps.unwrap()[0], 1024.);
    assert_eq!(full.value.taps.unwrap()[31], 2111.);
    assert!(AttentionInput::local(&data[..8599]).is_none());
    assert!(AttentionInput::full(&data, k, v).is_none());
    assert!(AttentionInput::full(shared, k, &v[..1055]).is_none());
}
