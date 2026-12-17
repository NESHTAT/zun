#[derive(Debug, PartialEq, Eq)]
pub enum AttentionError {
    InvalidLayout,
    ShapeMismatch,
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
        self.decode_from(0, query, output)
    }

    pub(crate) fn decode_from(
        &self,
        first: usize,
        query: &[f32],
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
        if heads.checked_mul(self.width) != Some(query.len())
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
            for t in start..tokens {
                let score = q
                    .iter()
                    .zip(&self.keys[row(t)])
                    .map(|(&x, &k)| f64::from(x) * f64::from(k))
                    .sum();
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
