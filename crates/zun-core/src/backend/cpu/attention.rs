#[derive(Debug, PartialEq, Eq)]
pub enum AttentionError {
    InvalidLayout,
    ShapeMismatch,
}

/// Inkling Mini. States are [head, 16],
/// profiles [16, 1024], indexed by age rather than physical cache slot.
#[derive(Clone, Copy)]
pub struct RelativeBias<'a> {
    pub states: &'a [f32],
    pub profiles: &'a [f32],
}

impl RelativeBias<'_> {
    fn for_head(self, h: usize) -> [f64; 16] {
        let mut v = self.states.as_chunks::<16>().0[h].map(f64::from);
        let norm = v.iter().map(|x| x * x).sum::<f64>().sqrt();
        let factor = (8. / (norm + 1e-6)).min(1.);
        for x in &mut v {
            *x *= factor;
        }
        v
    }
}

/// One causal decode step. Queries are [head, channel], K/V are
/// [token, group, channel] in chronological order through the current token.
/// The per-head sink contributes to the denominator but has zero value.
pub struct Attention<'a> {
    pub width: usize,
    pub groups: usize,
    pub window: Option<usize>,
    pub keys: &'a [f32],
    pub values: &'a [f32],
    pub sinks: &'a [f32],
}

impl Attention<'_> {
    /// Scale 1.0, as used by Inkling. Input normalization and output gates
    /// are separate operations. This is the f64 reference for the inner sum.
    pub fn decode(&self, query: &[f32], output: &mut [f32]) -> Result<(), AttentionError> {
        self.decode_from(0, query, None, output)
    }

    /// Full Inkling attention scales query and relative logits together
    /// beyond 8192 tokens. The sink and local layers stay unscaled.
    pub fn decode_relative(
        &self,
        query: &[f32],
        bias: RelativeBias<'_>,
        output: &mut [f32],
    ) -> Result<(), AttentionError> {
        self.decode_from(0, query, Some(bias), output)
    }

    pub(crate) fn decode_from(
        &self,
        first: usize,
        query: &[f32],
        bias: Option<RelativeBias<'_>>,
        output: &mut [f32],
    ) -> Result<(), AttentionError> {
        let heads = self.sinks.len();
        let stride = self
            .width
            .checked_mul(self.groups)
            .ok_or(AttentionError::InvalidLayout)?;
        if stride == 0 || heads == 0 || !heads.is_multiple_of(self.groups) || self.window == Some(0) {
            return Err(AttentionError::InvalidLayout);
        }
        if bias
            .is_some_and(|b| heads.checked_mul(16) != Some(b.states.len()) || b.profiles.len() != 16 * 1024)
            || heads.checked_mul(self.width) != Some(query.len())
            || output.len() != query.len()
            || self.keys.is_empty()
            || self.keys.len() != self.values.len()
            || !self.keys.len().is_multiple_of(stride)
        {
            return Err(AttentionError::ShapeMismatch);
        }
        let tokens = self.keys.len() / stride;
        if first >= tokens {
            return Err(AttentionError::InvalidLayout);
        }
        let start = tokens.saturating_sub(self.window.unwrap_or(tokens));
        let scale = if bias.is_some() && self.window.is_none() && tokens > 8192 {
            1. + 0.1 * (tokens as f64 / 8192.).ln()
        } else {
            1.
        };
        let mut logits = Vec::with_capacity(tokens - start);
        let mut sum = vec![0f64; self.width];
        for (h, (q, y)) in query
            .chunks_exact(self.width)
            .zip(output.chunks_exact_mut(self.width))
            .enumerate()
        {
            let group = h / (heads / self.groups);
            let row = |t: usize| {
                let i = ((first + t) % tokens) * stride + group * self.width;
                i..i + self.width
            };
            logits.clear();
            let sink = f64::from(self.sinks[h]);
            let mut max = sink;
            let relative = bias.map(|b| (b.for_head(h), b.profiles));
            for t in start..tokens {
                let mut score: f64 = q
                    .iter()
                    .zip(&self.keys[row(t)])
                    .map(|(&x, &k)| f64::from(x) * f64::from(k))
                    .sum();
                let age = tokens - 1 - t;
                if let Some((state, profiles)) = &relative
                    && age < 1024
                {
                    score += state
                        .iter()
                        .enumerate()
                        .map(|(c, x)| x * f64::from(profiles[c * 1024 + age]))
                        .sum::<f64>();
                }
                score *= scale;
                max = max.max(score);
                logits.push(score);
            }
            let mut denominator = (sink - max).exp();
            sum.fill(0.);
            for (t, &score) in (start..tokens).zip(&logits) {
                let weight = (score - max).exp();
                denominator += weight;
                for (acc, &value) in sum.iter_mut().zip(&self.values[row(t)]) {
                    *acc += weight * f64::from(value);
                }
            }
            for (out, &n) in y.iter_mut().zip(&sum) {
                *out = (n / denominator) as f32;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_scaling_keeps_sink_fixed_and_uses_live_length() {
        use crate::kv::KvCache;
        let mut cache = KvCache::new(16384, None, 1, 1, 16384 * 8).unwrap();
        let mut profiles = vec![0.; 16384];
        profiles[0] = 4.;
        let mut states = [0.; 16];
        states[0] = 1.;
        let bias = RelativeBias {
            states: &states,
            profiles: &profiles,
        };
        for _ in 0..16383 {
            cache.append(&[0.], &[0.]).unwrap();
        }
        cache.append(&[6.], &[1.]).unwrap();
        let mut out = [0.];
        cache
            .decode_with_bias(&[1.], &[10.], Some(bias), &mut out)
            .unwrap();
        // exp(10 * (1 + 0.1 ln 2)) = 2 exp(10).
        let w = 10_f64.exp();
        assert_eq!(out[0], (2. * w / (16383. + 3. * w)) as f32);
        cache.reset();
        cache.append(&[6.], &[1.]).unwrap();
        cache
            .decode_with_bias(&[1.], &[10.], Some(bias), &mut out)
            .unwrap();
        assert_eq!(out, [0.5]);
    }

    #[test]
    fn relative_distance_cutoff_and_clip() {
        let mut values = vec![0.; 1025];
        values[0] = 1.;
        values[1] = 2.;
        let mut profiles = vec![0.; 16384];
        profiles[1023] = 1.;
        profiles[1024] = 100.;
        let mut states = [0.; 16];
        states[0] = 16.;
        let a = Attention {
            width: 1,
            groups: 1,
            window: None,
            keys: &[0.; 1025],
            values: &values,
            sinks: &[0.],
        };
        let mut y = [0.];
        a.decode_relative(
            &[0.],
            RelativeBias {
                states: &states,
                profiles: &profiles,
            },
            &mut y,
        )
        .unwrap();
        let w = (128_f64 / (16. + 1e-6)).exp();
        assert_eq!(y[0], ((1. + 2. * w) / (1025. + w)) as f32);
        assert_eq!(
            a.decode_relative(
                &[0.],
                RelativeBias {
                    states: &states[..15],
                    profiles: &profiles
                },
                &mut y
            ),
            Err(AttentionError::ShapeMismatch)
        );
    }

    #[test]
    fn groups_sink_and_window_have_distinct_effects() {
        let mut attention = Attention {
            width: 1,
            groups: 2,
            window: None,
            keys: &[1000.; 4],
            values: &[3., 6., 9., 12.],
            sinks: &[1000., 0., 1000., 0.],
        };
        let mut y = [0.; 4];
        attention.decode(&[1.; 4], &mut y).unwrap();
        assert_eq!(y, [4., 6., 6., 9.]);
        attention.window = Some(1);
        attention.decode(&[1.; 4], &mut y).unwrap();
        assert_eq!(y, [4.5, 9., 6., 12.]);
        attention.groups = 3;
        assert_eq!(
            attention.decode(&[1.; 4], &mut y),
            Err(AttentionError::InvalidLayout)
        );
        attention.groups = 2;
        attention.values = &[1.; 3];
        assert_eq!(
            attention.decode(&[1.; 4], &mut y),
            Err(AttentionError::ShapeMismatch)
        );
        assert_eq!(y, [4.5, 9., 6., 12.]);
    }
}
