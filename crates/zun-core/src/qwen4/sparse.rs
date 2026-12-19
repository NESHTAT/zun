//! CPU reference for Qwen4 text attention, including the block index and FP32 KV.
const WIDTH: usize = 256;
const GROUPS: usize = 2;
const HEADS: usize = 16;
const ROW: usize = GROUPS * WIDTH;
const OUTPUT: usize = HEADS * WIDTH;
const BLOCK: usize = 4;
const BUDGET: usize = 512;
const INDEX: usize = 128;
pub const INPUT: usize = 2 * OUTPUT + 2 * ROW + 5 * INDEX;

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    Shape,
    Selection,
    NonFinite,
}

/// Text positions share one coordinate across all three rotary axes.
fn prepare<const D: usize>(row: &[f32; D], scale: &[f32], position: usize) -> Result<[f32; D], Error> {
    if scale.len() != D {
        return Err(Error::Shape);
    }
    let rms = (row.iter().map(|&x| f64::from(x).powi(2)).sum::<f64>() / D as f64 + 1e-6).sqrt();
    let mut y: [f64; D] = std::array::from_fn(|i| f64::from(row[i]) * (1. + f64::from(scale[i])) / rms);
    for i in 0..32 {
        let angle = position as f64 * 10_000_000f64.powf(-(i as f64) / 32.);
        let (s, c) = angle.sin_cos();
        (y[i], y[i + 32]) = (c * y[i] - s * y[i + 32], s * y[i] + c * y[i + 32]);
    }
    let result = y.map(|x| x as f32);
    if result.iter().any(|x| !x.is_finite()) {
        return Err(Error::NonFinite);
    }
    Ok(result)
}

pub struct Parameters<'a> {
    pub query: &'a [f32],
    pub key: &'a [f32],
    pub index_query: &'a [f32],
    pub index_key: &'a [f32],
}

#[derive(Default)]
pub struct State {
    index: Index,
    keys: Vec<f32>,
    values: Vec<f32>,
}

impl State {
    pub fn positions(&self) -> usize {
        self.index.tokens
    }

    /// Retain the appended row only when the rest of the layer succeeds.
    pub(super) fn step<T, E: From<Error>>(
        &mut self,
        projected: &[f32],
        p: &Parameters<'_>,
        finish: impl FnOnce(&[f32]) -> Result<T, E>,
    ) -> Result<T, E> {
        let n = self.index.tokens;
        let pending = self.index.pending;
        let result = self
            .append(projected, p)
            .map_err(E::from)
            .and_then(|y| finish(&y));
        if result.is_err() {
            self.index.tokens = n;
            self.index.pending = pending;
            self.index.keys.truncate(n / BLOCK * INDEX);
            self.keys.truncate(n * ROW);
            self.values.truncate(n * ROW);
        }
        result
    }

    fn append(&mut self, projected: &[f32], p: &Parameters<'_>) -> Result<Vec<f32>, Error> {
        if projected.len() != INPUT || self.index.tokens >= 131072 {
            return Err(Error::Shape);
        }
        if projected.iter().any(|x| !x.is_finite()) {
            return Err(Error::NonFinite);
        }
        let (q, rest) = projected.split_at(OUTPUT);
        let (k, rest) = rest.split_at(ROW);
        let (v, rest) = rest.split_at(ROW);
        let (iq, rest) = rest.split_at(4 * INDEX);
        let (ik, gates) = rest.split_at(INDEX);
        let pos = self.index.tokens;
        let mut query = Vec::with_capacity(OUTPUT);
        for head in q.as_chunks::<WIDTH>().0 {
            query.extend_from_slice(&prepare(head, p.query, pos)?);
        }
        for group in k.as_chunks::<WIDTH>().0 {
            self.keys.extend_from_slice(&prepare(group, p.key, pos)?);
        }
        self.values.extend_from_slice(v);
        self.index.push(ik, p.index_key)?;
        let selected = self.index.select(iq, p.index_query)?;
        let mut y = attend(&query, &self.keys, &self.values, &selected)?;
        for (x, &g) in y.iter_mut().zip(gates) {
            *x = (f64::from(*x) / (1. + (-f64::from(g)).exp())) as f32;
        }
        Ok(y)
    }
}

/// One layer, one text sequence. Keep only complete pooled keys and the unfinished sum.
pub struct Index {
    keys: Vec<f32>,
    pending: [f64; INDEX],
    tokens: usize,
}

impl Default for Index {
    fn default() -> Self {
        Self {
            keys: Vec::new(),
            pending: [0.; INDEX],
            tokens: 0,
        }
    }
}

impl Index {
    /// Append a raw index key. Mean pooling precedes normalization and rotation.
    pub fn push(&mut self, key: &[f32], scale: &[f32]) -> Result<(), Error> {
        if self.tokens >= 131072 || key.len() != INDEX || scale.len() != INDEX {
            return Err(Error::Shape);
        }
        if key.iter().chain(scale).any(|x| !x.is_finite()) {
            return Err(Error::NonFinite);
        }
        let sum: [f64; INDEX] = std::array::from_fn(|i| self.pending[i] + f64::from(key[i]));
        if (self.tokens + 1).is_multiple_of(BLOCK) {
            let mean = sum.map(|x| (x / BLOCK as f64) as f32);
            let row = prepare(&mean, scale, self.tokens + 1 - BLOCK)?;
            self.keys.extend_from_slice(&row);
            self.pending.fill(0.);
        } else {
            self.pending = sum;
        }
        self.tokens += 1;
        Ok(())
    }

    /// Query the prefix including the most recently appended token.
    pub fn select(&self, query: &[f32], scale: &[f32]) -> Result<Vec<usize>, Error> {
        if self.tokens == 0 || query.len() != 4 * INDEX || scale.len() != INDEX {
            return Err(Error::Shape);
        }
        if query.iter().chain(scale).any(|x| !x.is_finite()) {
            return Err(Error::NonFinite);
        }
        if self.tokens / BLOCK <= BUDGET {
            return positions(self.tokens, &[]);
        }
        let mut heads = Vec::with_capacity(query.len());
        for row in query.as_chunks::<INDEX>().0 {
            heads.extend_from_slice(&prepare(row, scale, self.tokens - 1)?);
        }
        positions(self.tokens, &block_scores(&heads, &self.keys)?)
    }
}

/// Four transformed index queries and one prepared key per complete block.
/// Rectify each head separately, before summing. No quantization here.
pub fn block_scores(query: &[f32], keys: &[f32]) -> Result<Vec<f32>, Error> {
    const D: usize = 128;
    if query.len() != 4 * D || !keys.len().is_multiple_of(D) || keys.len() / D > 131072 / BLOCK {
        return Err(Error::Shape);
    }
    if query.iter().chain(keys).any(|x| !x.is_finite()) {
        return Err(Error::NonFinite);
    }
    keys.as_chunks::<D>()
        .0
        .iter()
        .map(|key| {
            let score = query
                .as_chunks::<D>()
                .0
                .iter()
                .map(|head| {
                    head.iter()
                        .zip(key)
                        .map(|(&a, &b)| f64::from(a) * f64::from(b))
                        .sum::<f64>()
                        .max(0.)
                })
                .sum::<f64>() as f32;
            score.is_finite().then_some(score).ok_or(Error::NonFinite)
        })
        .collect()
}

/// One score per complete block. A partial causal tail is always visible.
/// Short prefixes do not require index scores.
pub fn positions(tokens: usize, scores: &[f32]) -> Result<Vec<usize>, Error> {
    let full = tokens / BLOCK;
    if !(1..=131072).contains(&tokens) || (scores.len() != full && !(full <= BUDGET && scores.is_empty())) {
        return Err(Error::Shape);
    }
    if scores.iter().any(|x| !x.is_finite()) {
        return Err(Error::NonFinite);
    }
    if full <= BUDGET {
        return Ok((0..tokens).collect());
    }
    let mut ids: Vec<_> = (0..full).collect();
    ids.select_nth_unstable_by(BUDGET, |&a, &b| {
        scores[b].partial_cmp(&scores[a]).unwrap().then(a.cmp(&b))
    });
    ids.truncate(BUDGET);
    ids.sort_unstable();
    Ok(ids
        .into_iter()
        .flat_map(|i| i * BLOCK..(i + 1) * BLOCK)
        .chain(full * BLOCK..tokens)
        .collect())
}

/// Chronological FP32 rows [token, group, channel] ending at the current token.
/// `selected` is a strictly increasing list of visible token indices, not block IDs.
/// Returns the ungated attention vector. Unselected rows are never read.
pub fn attend(query: &[f32], keys: &[f32], values: &[f32], selected: &[usize]) -> Result<Vec<f32>, Error> {
    if query.len() != OUTPUT || keys.len() != values.len() || !keys.len().is_multiple_of(ROW) {
        return Err(Error::Shape);
    }
    if selected.is_empty()
        || selected.len() > BUDGET * BLOCK + (keys.len() / ROW) % BLOCK
        || selected.windows(2).any(|p| p[0] >= p[1])
        || selected[selected.len() - 1] >= keys.len() / ROW
    {
        return Err(Error::Selection);
    }
    let mut output = Vec::with_capacity(OUTPUT);
    for (head, q) in query.as_chunks::<WIDTH>().0.iter().enumerate() {
        let group = head / (HEADS / GROUPS);
        let mut peak = f64::NEG_INFINITY;
        let mut mass = 0.;
        let mut sum = [0f64; WIDTH];
        for &token in selected {
            let start = token * ROW + group * WIDTH;
            let key = &keys[start..start + WIDTH];
            let value = &values[start..start + WIDTH];
            let score = q
                .iter()
                .zip(key)
                .map(|(&a, &b)| f64::from(a) * f64::from(b))
                .sum::<f64>()
                / (WIDTH as f64).sqrt();
            if !score.is_finite() {
                return Err(Error::NonFinite);
            }
            // Online softmax: rescale prior terms only when a new maximum arrives.
            let next = peak.max(score);
            let prior = (peak - next).exp();
            let weight = (score - next).exp();
            mass = prior * mass + weight;
            for (s, &x) in sum.iter_mut().zip(value) {
                *s = prior * *s + weight * f64::from(x);
            }
            peak = next;
        }
        output.extend(sum.map(|x| (x / mass) as f32));
    }
    if output.iter().any(|x| !x.is_finite()) {
        return Err(Error::NonFinite);
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_block_completion_restores_kv_and_partial_index() {
        let p = Parameters {
            query: &[0.; WIDTH],
            key: &[0.; WIDTH],
            index_query: &[0.; INDEX],
            index_key: &[0.; INDEX],
        };
        let mut state = State::default();
        let mut row = vec![0.; INPUT];
        row[OUTPUT + 2 * ROW + 4 * INDEX] = 1.;
        row[INPUT - OUTPUT] = 3f32.ln();
        for i in 1..=3 {
            row[OUTPUT + ROW] = i as f32;
            state.step(&row, &p, |_| Ok::<_, Error>(())).unwrap();
        }
        row[OUTPUT + ROW] = 100.;
        assert_eq!(
            state.step(&row, &p, |_| Err::<(), _>(Error::Selection)),
            Err(Error::Selection)
        );
        assert_eq!(state.positions(), 3);
        assert_eq!(state.index.pending[0], 3.);
        assert!(state.index.keys.is_empty());
        row[OUTPUT + ROW] = 4.;
        state
            .step(&row, &p, |y| {
                assert!((y[0] - 1.875).abs() < 1e-6);
                assert_eq!(y[WIDTH], 1.25);
                assert_eq!(y[8 * WIDTH], 0.);
                Ok::<_, Error>(())
            })
            .unwrap();
        assert_eq!(state.index.keys.len(), INDEX);
        assert_eq!(state.keys.len(), 4 * ROW);
    }

    #[test]
    fn index_pools_before_normalization_and_rotates_at_block_start() {
        let mut index = Index::default();
        let mut key = [0.; INDEX];
        let mut scale = [0.; INDEX];
        scale[0] = 1.;
        for i in 0..8 {
            key[0] = if i % 4 == 0 { 4. } else { 0. };
            key[64] = 1.;
            index.push(&key, &scale).unwrap();
        }
        let gain = (2. / 128. + 1e-6_f64).sqrt().recip();
        assert!((f64::from(index.keys[0]) - 2. * gain).abs() < 1e-6);
        assert!((f64::from(index.keys[INDEX + 32]) - 2. * gain * 4f64.sin()).abs() < 1e-6);
        assert!((f64::from(index.keys[INDEX + 64]) - gain).abs() < 1e-6);
    }

    #[test]
    fn streaming_index_selects_distant_key_and_keeps_tail() {
        let mut index = Index::default();
        let scale = [0.; INDEX];
        let mut key = [0.; INDEX];
        for i in 0..2053 {
            key[100] = if i < 4 { -1. } else { 1. };
            index.push(&key, &scale).unwrap();
        }
        assert_eq!(index.push(&[f32::NAN; INDEX], &scale), Err(Error::NonFinite));
        let mut q = [0.; 4 * INDEX];
        q[100] = 1.;
        assert_eq!(index.select(&q, &scale).unwrap(), (4..2053).collect::<Vec<_>>());
    }

    #[test]
    fn negative_heads_cannot_cancel_positive_evidence() {
        let mut q = [0.; 512];
        q[0] = 2.;
        q[128] = -9.;
        q[256 + 1] = 3.;
        q[384 + 1] = 1.;
        let mut k = [0.; 256];
        k[0] = 1.;
        k[1] = 2.;
        k[128] = -1.;
        assert_eq!(block_scores(&q, &k).unwrap(), [10., 9.]);
        k[2] = f32::NAN;
        assert_eq!(block_scores(&q, &k), Err(Error::NonFinite));
    }

    #[test]
    fn distant_rows_share_kv_but_not_query_scores() {
        let mut q = vec![0.; OUTPUT];
        let mut k = vec![f32::NAN; 2050 * ROW];
        let mut v = k.clone();
        for t in [0, 2049] {
            k[t * ROW..][..ROW].fill(0.);
            v[t * ROW..][..ROW].fill(0.);
        }
        q[7 * WIDTH] = 16.;
        q[8 * WIDTH] = -16.;
        k[2049 * ROW] = 3f32.ln();
        k[WIDTH] = 10000.;
        k[2049 * ROW + WIDTH] = -10000.;
        v[2049 * ROW + 5] = 4.;
        v[2049 * ROW + WIDTH + 5] = 10.;
        let y = attend(&q, &k, &v, &[0, 2049]).unwrap();
        assert_eq!(y.len(), OUTPUT);
        assert_eq!(y[5], 2.);
        assert!((y[7 * WIDTH + 5] - 3.).abs() < 1e-6);
        assert_eq!(y[8 * WIDTH + 5], 10.);
        assert_eq!(y[15 * WIDTH + 5], 5.);
        assert_eq!(attend(&q, &k, &v, &[1]), Err(Error::NonFinite));
    }

    #[test]
    fn ranking_starts_at_the_513th_complete_block() {
        assert_eq!(positions(2051, &[]).unwrap(), (0..2051).collect::<Vec<_>>());
        assert_eq!(positions(2052, &[]), Err(Error::Shape));
        let mut scores = [0.; 513];
        assert_eq!(positions(2052, &scores).unwrap(), (0..2048).collect::<Vec<_>>());
        scores[0] = -1.;
        assert_eq!(positions(2055, &scores).unwrap(), (4..2055).collect::<Vec<_>>());
        scores[0] = f32::NAN;
        assert_eq!(positions(2055, &scores), Err(Error::NonFinite));
    }

    #[test]
    fn rejects_invalid_prefix_and_duplicate_votes() {
        let q = [0.; OUTPUT];
        let rows = [0.; ROW * 2];
        for selection in [&[][..], &[1, 0], &[1, 1], &[2], &[usize::MAX]] {
            assert_eq!(attend(&q, &rows, &rows, selection), Err(Error::Selection));
        }
        assert_eq!(attend(&q, &rows, &rows[1..], &[0]), Err(Error::Shape));
    }
}
