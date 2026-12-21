//! CPU reference for Qwen4 text attention, including the block index and paged KV.
const WIDTH: usize = 256;
const GROUPS: usize = 2;
const HEADS: usize = 16;
const ROW: usize = GROUPS * WIDTH;
const OUTPUT: usize = HEADS * WIDTH;
const BLOCK: usize = 4;
const BUDGET: usize = 512;
const INDEX: usize = 128;
pub const PAGE_TOKENS: usize = 16;
const PAIR: usize = 2 * ROW;
pub const PAGE_BYTES: usize = PAGE_TOKENS * PAIR * size_of::<f32>();
const GROUP: usize = 64;

#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub enum KvFormat {
    #[default]
    Fp32,
    Q8,
}

impl KvFormat {
    pub const fn page_bytes(self) -> usize {
        match self {
            Self::Fp32 => PAGE_BYTES,
            Self::Q8 => PAGE_TOKENS * size_of::<Quantized>(),
        }
    }

    /// Page payload across the ten sparse layers of the 40-layer text graph.
    pub fn graph_bytes(self, positions: u32) -> u64 {
        u64::from(positions).div_ceil(PAGE_TOKENS as u64) * self.page_bytes() as u64 * 10
    }
}

#[derive(Clone)]
struct Quantized {
    codes: [i8; PAIR],
    scales: [f32; PAIR / GROUP],
}

impl Quantized {
    fn encode(&mut self, data: &[f32; PAIR]) {
        for (i, src) in data.as_chunks::<GROUP>().0.iter().enumerate() {
            let peak = src.iter().fold(0f32, |a, x| a.max(x.abs()));
            let scale = (peak / 127.).max(f32::MIN_POSITIVE);
            self.scales[i] = scale;
            for (dst, &x) in self.codes[i * GROUP..].iter_mut().zip(src) {
                *dst = (x / scale).round().clamp(-127., 127.) as i8;
            }
        }
    }

    fn decode(&self, data: &mut [f32; PAIR]) {
        for (i, dst) in data.as_chunks_mut::<GROUP>().0.iter_mut().enumerate() {
            for (x, &code) in dst.iter_mut().zip(&self.codes[i * GROUP..]) {
                *x = f32::from(code) * self.scales[i];
            }
        }
    }
}

enum Page {
    Fp32(Box<[[f32; PAIR]]>),
    Q8(Box<[Quantized]>),
}

impl Page {
    fn new(format: KvFormat) -> Self {
        match format {
            KvFormat::Fp32 => Self::Fp32(vec![[0.; PAIR]; PAGE_TOKENS].into_boxed_slice()),
            KvFormat::Q8 => Self::Q8(
                vec![
                    Quantized {
                        codes: [0; PAIR],
                        scales: [0.; PAIR / GROUP]
                    };
                    PAGE_TOKENS
                ]
                .into_boxed_slice(),
            ),
        }
    }
}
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
    // One allocation per page. Growing the directory moves pointers only.
    pages: Vec<Page>,
    format: KvFormat,
}

impl State {
    pub fn with_format(format: KvFormat) -> Self {
        Self {
            format,
            ..Self::default()
        }
    }

    pub fn positions(&self) -> usize {
        self.index.tokens
    }

    /// Allocated KV payload only, excluding index and allocator metadata.
    pub fn kv_bytes(&self) -> usize {
        self.pages.len() * self.format.page_bytes()
    }

    fn row<'a>(&'a self, token: usize, scratch: &'a mut [f32; PAIR]) -> (&'a [f32], &'a [f32]) {
        let slot = token % PAGE_TOKENS;
        match &self.pages[token / PAGE_TOKENS] {
            Page::Fp32(rows) => rows[slot].split_at(ROW),
            Page::Q8(rows) => {
                rows[slot].decode(scratch);
                scratch.split_at(ROW)
            }
        }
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
            self.pages.truncate(n.div_ceil(PAGE_TOKENS));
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
        let mut pair = [0.; PAIR];
        let (key, value) = pair.split_at_mut(ROW);
        for (dst, group) in key
            .as_chunks_mut::<WIDTH>()
            .0
            .iter_mut()
            .zip(k.as_chunks::<WIDTH>().0)
        {
            *dst = prepare(group, p.key, pos)?;
        }
        value.copy_from_slice(v);
        if pos.is_multiple_of(PAGE_TOKENS) {
            self.pages.push(Page::new(self.format));
        }
        let slot = pos % PAGE_TOKENS;
        match &mut self.pages[pos / PAGE_TOKENS] {
            Page::Fp32(rows) => rows[slot] = pair,
            Page::Q8(rows) => rows[slot].encode(&pair),
        }
        self.index.push(ik, p.index_key)?;
        let selected = self.index.select(iq, p.index_query)?;
        let mut y = attend_rows(&query, self.positions(), &selected, Rows::Paged(self))?;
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
        // Both inputs were checked by prepare; still reject overflow in the score.
        let scores = self
            .keys
            .as_chunks::<INDEX>()
            .0
            .iter()
            .map(|key| block_score(&heads, key));
        ranked_positions(self.tokens, scores)
    }
}

/// Four transformed index queries and one prepared key per complete block.
/// Rectify each head separately, before summing. No quantization here.
pub fn block_scores(query: &[f32], keys: &[f32]) -> Result<Vec<f32>, Error> {
    if query.len() != 4 * INDEX || !keys.len().is_multiple_of(INDEX) || keys.len() / INDEX > 131072 / BLOCK {
        return Err(Error::Shape);
    }
    if query.iter().chain(keys).any(|x| !x.is_finite()) {
        return Err(Error::NonFinite);
    }
    keys.as_chunks::<INDEX>()
        .0
        .iter()
        .map(|key| block_score(query, key))
        .collect()
}

fn block_score(query: &[f32], key: &[f32; INDEX]) -> Result<f32, Error> {
    let score = query
        .as_chunks::<INDEX>()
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
}

// Keep the best 512 from each accumulated prefix. Earlier IDs win ties,
// including signed zero. At most 1024 (score, ID) pairs are live.
fn ranked_positions(
    tokens: usize,
    scores: impl Iterator<Item = Result<f32, Error>>,
) -> Result<Vec<usize>, Error> {
    let full = tokens / BLOCK;
    let mut candidates = Vec::with_capacity((2 * BUDGET).min(full));
    for (id, score) in scores.enumerate() {
        candidates.push((score?, id as u32));
        if candidates.len() > BUDGET && (candidates.len() == 2 * BUDGET || id + 1 == full) {
            candidates
                .select_nth_unstable_by(BUDGET, |a, b| b.0.partial_cmp(&a.0).unwrap().then(a.1.cmp(&b.1)));
            candidates.truncate(BUDGET);
        }
    }
    candidates.sort_unstable_by_key(|&(_, id)| id);
    let mut selected = Vec::with_capacity(BUDGET * BLOCK + tokens % BLOCK);
    for (_, id) in candidates {
        let start = id as usize * BLOCK;
        selected.extend(start..start + BLOCK);
    }
    selected.extend(full * BLOCK..tokens);
    Ok(selected)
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
    ranked_positions(tokens, scores.iter().copied().map(Ok))
}

/// Chronological FP32 rows [token, group, channel] ending at the current token.
/// `selected` is a strictly increasing list of visible token indices, not block IDs.
/// Returns the ungated attention vector. Unselected rows are never read.
pub fn attend(query: &[f32], keys: &[f32], values: &[f32], selected: &[usize]) -> Result<Vec<f32>, Error> {
    if keys.len() != values.len() || !keys.len().is_multiple_of(ROW) {
        return Err(Error::Shape);
    }
    attend_rows(query, keys.len() / ROW, selected, Rows::Flat(keys, values))
}

enum Rows<'a> {
    Flat(&'a [f32], &'a [f32]),
    Paged(&'a State),
}

fn attend_rows(query: &[f32], tokens: usize, selected: &[usize], rows: Rows<'_>) -> Result<Vec<f32>, Error> {
    if query.len() != OUTPUT {
        return Err(Error::Shape);
    }
    if selected.is_empty()
        || selected.len() > BUDGET * BLOCK + tokens % BLOCK
        || selected.windows(2).any(|p| p[0] >= p[1])
        || selected[selected.len() - 1] >= tokens
    {
        return Err(Error::Selection);
    }
    let mut peaks = [f64::NEG_INFINITY; HEADS];
    let mut masses = [0.; HEADS];
    let mut sums = vec![[0f64; WIDTH]; HEADS];
    let mut scratch = [0.; PAIR];
    // Visit each selected row once, sharing the decoded pair across all heads.
    for &token in selected {
        let (keys, values) = match &rows {
            Rows::Flat(k, v) => (&k[token * ROW..][..ROW], &v[token * ROW..][..ROW]),
            Rows::Paged(state) => state.row(token, &mut scratch),
        };
        for (head, q) in query.as_chunks::<WIDTH>().0.iter().enumerate() {
            let group = head / (HEADS / GROUPS);
            let peak = peaks[head];
            let start = group * WIDTH;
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
            masses[head] = prior * masses[head] + weight;
            for (s, &x) in sums[head].iter_mut().zip(value) {
                *s = prior * *s + weight * f64::from(x);
            }
            peaks[head] = next;
        }
    }
    let mut output = Vec::with_capacity(OUTPUT);
    for (sum, mass) in sums.into_iter().zip(masses) {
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
    fn q8_attention_crosses_page_and_matches_independent_fixture() {
        let p = Parameters {
            query: &[0.; WIDTH],
            key: &[0.; WIDTH],
            index_query: &[0.; INDEX],
            index_key: &[0.; INDEX],
        };
        let mut fp = State::default();
        let mut q8 = State::with_format(KvFormat::Q8);
        let mut row = vec![0.; INPUT];
        // Keep the rotary channels zero to isolate quantization from trig differences.
        for h in 0..HEADS {
            for j in 64..WIDTH {
                row[h * WIDTH + j] = (((j * 7 + h * 11) % 101) as f32 - 50.) / 64.;
            }
        }
        for t in 0..=16 {
            for g in 0..GROUPS {
                for j in 0..WIDTH {
                    let at = OUTPUT + g * WIDTH + j;
                    if j >= 64 {
                        row[at] = (((j * 13 + t * 17 + g * 5) % 97) as f32 - 48.) / 64.;
                    }
                    row[at + ROW] = (((j * 23 + g * 9 + t * 29) % 139) as f32 - 69.) / 64.;
                }
            }
            if t == 16 {
                assert_eq!(
                    q8.step(&row, &p, |_| Err::<(), _>(Error::Selection)),
                    Err(Error::Selection)
                );
                assert_eq!((q8.positions(), q8.kv_bytes()), (16, 17408));
            }
            let a = fp.step(&row, &p, |y| Ok::<_, Error>(y.to_vec())).unwrap();
            let b = q8.step(&row, &p, |y| Ok::<_, Error>(y.to_vec())).unwrap();
            if t == 16 {
                assert_eq!(q8.kv_bytes(), 34816);
                assert_eq!(fp.kv_bytes(), 131072);
                let errors: Vec<_> = a
                    .iter()
                    .zip(&b)
                    .map(|(&x, &y)| (f64::from(x) - f64::from(y)).abs())
                    .collect();
                let peak = errors.iter().copied().fold(0., f64::max);
                let rms = (errors.iter().map(|x| x * x).sum::<f64>() / OUTPUT as f64).sqrt();
                assert!((peak - 0.0014738664).abs() < 1e-6, "{peak}");
                assert!((rms - 0.00043734023).abs() < 1e-7, "{rms}");
            }
        }
    }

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
        assert_eq!(state.kv_bytes(), PAGE_BYTES);
    }

    #[test]
    fn page_boundary_rollback_and_retry_match_flat_attention() {
        let p = Parameters {
            query: &[0.; WIDTH],
            key: &[0.; WIDTH],
            index_query: &[0.; INDEX],
            index_key: &[0.; INDEX],
        };
        let mut state = State::default();
        let mut row = vec![0.; INPUT];
        let mut keys = Vec::new();
        let mut values = Vec::new();
        assert_eq!(state.kv_bytes(), 0);
        for pos in 0..=PAGE_TOKENS {
            if pos == PAGE_TOKENS {
                row[OUTPUT + ROW..OUTPUT + 2 * ROW].fill(999.);
                assert_eq!(
                    state.step(&row, &p, |_| Err::<(), _>(Error::Selection)),
                    Err(Error::Selection)
                );
                assert_eq!(state.kv_bytes(), 65536);
                assert_eq!(state.positions(), pos);
            }
            for i in 0..ROW {
                row[OUTPUT + i] = ((i + pos) % 17) as f32 - 8.;
                row[OUTPUT + ROW + i] = (pos * ROW + i) as f32;
            }
            for group in row[OUTPUT..OUTPUT + ROW].as_chunks::<WIDTH>().0 {
                keys.extend(prepare(group, p.key, pos).unwrap());
            }
            values.extend_from_slice(&row[OUTPUT + ROW..OUTPUT + 2 * ROW]);
            state.step(&row, &p, |_| Ok::<_, Error>(())).unwrap();
        }
        assert_eq!(state.kv_bytes(), 131072);
        let q: Vec<_> = (0..OUTPUT).map(|i| (i % 7) as f32 / 16.).collect();
        let selected = [0, 5, PAGE_TOKENS - 1, PAGE_TOKENS];
        let expected = attend(&q, &keys, &values, &selected).unwrap();
        let actual = attend_rows(&q, state.positions(), &selected, Rows::Paged(&state)).unwrap();
        assert_eq!(actual, expected);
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
    fn bounded_ranking_matches_full_sort_at_boundaries_and_128k() {
        for tokens in [2052, 4095, 4096, 4099, 4100, 6144, 65535, 131071, 131072] {
            let full = tokens / BLOCK;
            let mut scores: Vec<_> = (0..full)
                .map(|i| match i % 7 {
                    0 => -0.,
                    1 => 0.,
                    _ => ((i * 37 + i / 11) % 23) as f32,
                })
                .collect();
            scores[full - 1] = 100.;
            let mut ids: Vec<_> = (0..full).collect();
            ids.sort_by(|&a, &b| scores[b].partial_cmp(&scores[a]).unwrap());
            ids.truncate(BUDGET);
            ids.sort_unstable();
            let expected: Vec<_> = ids
                .into_iter()
                .flat_map(|i| i * BLOCK..(i + 1) * BLOCK)
                .chain(full * BLOCK..tokens)
                .collect();
            assert_eq!(positions(tokens, &scores).unwrap(), expected);
        }
        let scores = (0..2048).map(|i| if i == 2047 { Err(Error::NonFinite) } else { Ok(1.) });
        assert_eq!(ranked_positions(8192, scores), Err(Error::NonFinite));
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
