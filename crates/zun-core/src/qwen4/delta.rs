//! Qwen4 CPU oracle between the input and output projections of one DeltaNet block.
const D: usize = 128;
const GROUPS: usize = 16;
const HEADS: usize = 32;
const Q: usize = GROUPS * D;
const V: usize = HEADS * D;
const FILTERED: usize = 2 * Q + V;
const EPS: f64 = 1e-6;
pub(super) const MATRIX_LEN: usize = V * D;
pub(super) const HISTORY_LEN: usize = 3 * FILTERED;
pub const INPUT: usize = FILTERED + V + 2 * HEADS;
pub const OUTPUT: usize = V;

pub struct Parameters<'a> {
    pub filter: &'a [f32],
    pub log_rate: &'a [f32],
    pub time_bias: &'a [f32],
    pub scale: &'a [f32],
}

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    Shape,
    NonFinite,
}

/// One independent state per layer and sequence, in chronological order.
#[derive(Clone)]
pub struct State {
    matrix: Vec<f32>,
    history: Vec<f32>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            matrix: vec![0.; MATRIX_LEN],
            history: vec![0.; HISTORY_LEN],
        }
    }
}

fn sigmoid(x: f64) -> f64 {
    (1. + (-x).exp()).recip()
}

fn decay(log_rate: f64, time: f64) -> f64 {
    // Work in log space so opposite extreme logits do not give infinity × zero.
    let log_step = if time < -40. {
        time
    } else {
        (time.max(0.) + (-time.abs()).exp().ln_1p()).ln()
    };
    (-(log_rate + log_step).exp()).exp()
}

fn normalize(row: &mut [f64], gain: f64) {
    let factor = gain / (EPS + row.iter().map(|x| x * x).sum::<f64>()).sqrt();
    for x in row {
        *x *= factor;
    }
}

impl State {
    /// Persistent FP32 buffers in the same order as the layer's scheduled spans.
    pub fn buffers(&self) -> (&[f32], &[f32]) {
        (&self.matrix, &self.history)
    }

    pub fn reset(&mut self) {
        self.matrix.fill(0.);
        self.history.fill(0.);
    }

    /// Input order: Q, K, V, output gate, update logits, time logits.
    /// Only commit the FP32 state and output after every head succeeds.
    pub fn step(&mut self, input: &[f32], p: &Parameters<'_>, output: &mut [f32]) -> Result<(), Error> {
        *self = self.preview(input, p, output)?;
        Ok(())
    }

    pub(super) fn preview(
        &self,
        input: &[f32],
        p: &Parameters<'_>,
        output: &mut [f32],
    ) -> Result<Self, Error> {
        if input.len() != INPUT
            || output.len() != OUTPUT
            || p.filter.len() != FILTERED * 4
            || p.log_rate.len() != HEADS
            || p.time_bias.len() != HEADS
            || p.scale.len() != D
        {
            return Err(Error::Shape);
        }
        if [input, p.filter, p.log_rate, p.time_bias, p.scale]
            .into_iter()
            .flatten()
            .any(|x| !x.is_finite())
        {
            return Err(Error::NonFinite);
        }
        let mut features = Vec::with_capacity(FILTERED);
        for (c, taps) in p.filter.as_chunks::<4>().0.iter().enumerate() {
            let mut x = f64::from(input[c]) * f64::from(taps[3]);
            for (row, &w) in self.history.as_chunks::<FILTERED>().0.iter().zip(taps) {
                x += f64::from(row[c]) * f64::from(w);
            }
            features.push(x * sigmoid(x));
        }
        let (queries, rest) = features.split_at_mut(Q);
        let (keys, values) = rest.split_at_mut(Q);
        for (q, k) in queries.chunks_mut(D).zip(keys.chunks_mut(D)) {
            normalize(q, (D as f64).sqrt().recip());
            normalize(k, 1.);
        }

        let mut next = vec![0f32; MATRIX_LEN];
        let mut result = vec![0f32; OUTPUT];
        for head in 0..HEADS {
            let group = head / (HEADS / GROUPS);
            let q = &queries[group * D..][..D];
            let k = &keys[group * D..][..D];
            let beta = sigmoid(input[FILTERED + V + head].into());
            let time = f64::from(input[FILTERED + V + HEADS + head]) + f64::from(p.time_bias[head]);
            let keep = decay(p.log_rate[head].into(), time);
            let mut readout = [0.; D];
            for (channel, y) in readout.iter_mut().enumerate() {
                let i = head * D + channel;
                let row = &self.matrix[i * D..][..D];
                let prediction = keep * row.iter().zip(k).map(|(&s, key)| f64::from(s) * key).sum::<f64>();
                let correction = beta * (values[i] - prediction);
                for j in 0..D {
                    let updated = keep * f64::from(row[j]) + correction * k[j];
                    next[i * D + j] = updated as f32;
                    *y += updated * q[j];
                }
            }
            let rms = (EPS + readout.iter().map(|x| x * x).sum::<f64>() / D as f64).sqrt();
            for (channel, y) in readout.iter().enumerate() {
                let i = head * D + channel;
                result[i] =
                    (y / rms * f64::from(p.scale[channel]) * sigmoid(input[FILTERED + i].into())) as f32;
            }
        }
        if next.iter().chain(&result).any(|x| !x.is_finite()) {
            return Err(Error::NonFinite);
        }
        let mut history = Vec::with_capacity(HISTORY_LEN);
        history.extend_from_slice(&self.history[FILTERED..]);
        history.extend_from_slice(&input[..FILTERED]);
        output.copy_from_slice(&result);
        Ok(Self {
            matrix: next,
            history,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn close(actual: f32, expected: f64) {
        assert!(
            (f64::from(actual) - expected).abs() < 1e-6,
            "{actual} != {expected}"
        );
    }

    #[test]
    fn paired_heads_correct_and_read_their_own_memory() {
        let mut state = State::default();
        let mut taps = vec![0.; FILTERED * 4];
        for w in taps.chunks_mut(4) {
            w[3] = 1.;
        }
        let p = Parameters {
            filter: &taps,
            log_rate: &[0.; HEADS],
            time_bias: &[0.; HEADS],
            scale: &[1.; D],
        };
        let mut input = vec![0.; INPUT];
        let mut out = vec![0.; OUTPUT];
        // Only the last Q/K group sees a key. The two value heads use
        // distinct beta and output gate logits, with a nonzero channel index.
        let column = 9;
        input[15 * D + column] = 1.;
        input[Q + 15 * D + column] = 1.;
        input[2 * Q..FILTERED].chunks_mut(D).for_each(|v| v[7] = 1.);
        input[FILTERED + V + 31] = 3f32.ln();
        input[FILTERED + 31 * D + 7] = -3f32.ln();
        let x = std::f64::consts::E / (1. + std::f64::consts::E);
        let key = x / (x * x + EPS).sqrt();
        let mut stored = [0.; 2];
        for turn in 0..2 {
            state.step(&input, &p, &mut out).unwrap();
            assert!(out[..30 * D].iter().all(|&x| x == 0.));
            for (lane, (beta, gate)) in [(0.5, 0.5), (0.75, 0.25)].into_iter().enumerate() {
                let i = (30 + lane) * D + 7;
                let value = if turn == 0 { x } else { 0. };
                stored[lane] = 0.5 * (1. - beta * key * key) * stored[lane] + beta * key * value;
                close(state.matrix[i * D + column], stored[lane]);
                let y = stored[lane] * key / 128f64.sqrt();
                close(out[i], gate * y / (EPS + y * y / 128.).sqrt());
            }
            input[2 * Q..FILTERED].fill(0.);
        }
        state.reset();
        state.step(&input, &p, &mut out).unwrap();
        assert!(out.iter().all(|&x| x == 0.));
    }

    #[test]
    fn delayed_filter_and_failed_steps_preserve_history() {
        let mut state = State::default();
        let mut taps = vec![0.; FILTERED * 4];
        for w in taps.chunks_mut(4) {
            w[0] = 1.;
        }
        let p = Parameters {
            filter: &taps,
            log_rate: &[0.; HEADS],
            time_bias: &[0.; HEADS],
            scale: &[1.; D],
        };
        let mut input = vec![0.; INPUT];
        let mut out = vec![0.; OUTPUT];
        for i in [0, Q, 2 * Q] {
            input[i] = 1.;
        }
        state.step(&input, &p, &mut out).unwrap();
        assert!(out.iter().all(|&x| x == 0.));
        input.fill(0.);
        out.fill(17.);
        assert_eq!(state.step(&input[1..], &p, &mut out), Err(Error::Shape));
        input[INPUT - 1] = f32::NAN;
        assert_eq!(state.step(&input, &p, &mut out), Err(Error::NonFinite));
        assert!(out.iter().all(|&x| x == 17.));
        input.fill(0.);
        for _ in 0..2 {
            state.step(&input, &p, &mut out).unwrap();
            assert_eq!(out[0], 0.);
        }
        state.step(&input, &p, &mut out).unwrap();
        assert!(out[0] > 0.);
        assert!(out[1..].iter().all(|&x| x == 0.));
        close(decay(1000., -1000.) as f32, (-1f64).exp());
    }
}
