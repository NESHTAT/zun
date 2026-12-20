//! Four residual streams for one text token. Projection logits are supplied separately.
const STREAMS: usize = 4;
const WIDTH: usize = 2048;
const RANK: usize = 256;

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    Shape,
    NonFinite,
}

fn check(values: &[f32], expected: usize) -> Result<(), Error> {
    if values.len() != expected {
        Err(Error::Shape)
    } else if values.iter().any(|x| !x.is_finite()) {
        Err(Error::NonFinite)
    } else {
        Ok(())
    }
}

fn sigmoid(x: f64) -> f64 {
    (1. + (-x).exp()).recip()
}

/// Between the reader's down and up projections.
pub fn activate(low: &mut [f32]) -> Result<(), Error> {
    check(low, RANK)?;
    for v in low {
        let x = f64::from(*v) / STREAMS as f64;
        *v = (x * sigmoid(x)) as f32;
    }
    Ok(())
}

#[derive(Clone)]
pub struct Streams(Vec<f32>);

impl Streams {
    pub(super) fn from_rows(rows: Vec<f32>) -> Result<Self, Error> {
        check(&rows, WIDTH * STREAMS)?;
        Ok(Self(rows))
    }

    pub fn expand(embedding: &[f32]) -> Result<Self, Error> {
        check(embedding, WIDTH)?;
        Ok(Self(embedding.repeat(STREAMS)))
    }

    pub fn rows(&self) -> &[f32] {
        &self.0
    }

    pub(super) fn normalized(&self, offsets: &[f32]) -> Result<Self, Error> {
        check(offsets, WIDTH * STREAMS)?;
        let mut result = self.clone();
        for (row, scale) in result
            .0
            .as_chunks_mut::<WIDTH>()
            .0
            .iter_mut()
            .zip(offsets.as_chunks::<WIDTH>().0)
        {
            let rms = (row.iter().map(|&x| f64::from(x).powi(2)).sum::<f64>() / WIDTH as f64 + 1e-6).sqrt();
            for (x, &s) in row.iter_mut().zip(scale) {
                *x = (f64::from(*x) * (1. + f64::from(s)) / rms) as f32;
            }
        }
        check(&result.0, WIDTH * STREAMS)?;
        Ok(result)
    }

    /// One independent logit per stream and channel, before any input rotation.
    pub fn read(&self, logits: &[f32]) -> Result<Vec<f32>, Error> {
        check(logits, WIDTH * STREAMS)?;
        let mut sum = [0f64; WIDTH];
        for (i, (&x, &g)) in self.0.iter().zip(logits).enumerate() {
            sum[i % WIDTH] += f64::from(x) * sigmoid(g.into());
        }
        Ok(sum.into_iter().map(|x| (x / STREAMS as f64) as f32).collect())
    }

    /// Injection uses a single scalar gate for every channel of a stream.
    pub fn inject(&mut self, update: &[f32], logits: &[f32]) -> Result<(), Error> {
        check(update, WIDTH)?;
        check(logits, STREAMS)?;
        let mut next = self.0.clone();
        for (row, &g) in next.as_chunks_mut::<WIDTH>().0.iter_mut().zip(logits) {
            let gain = 2. * sigmoid(f64::from(g) / STREAMS as f64);
            for (x, &delta) in row.iter_mut().zip(update) {
                *x = (f64::from(*x) + gain * f64::from(delta)) as f32;
                if !x.is_finite() {
                    return Err(Error::NonFinite);
                }
            }
        }
        self.0 = next;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn injection_is_per_stream_but_read_is_per_channel() {
        let mut s = Streams::expand(&[2.; WIDTH]).unwrap();
        let mut low = [4. * 3f32.ln(); RANK];
        activate(&mut low).unwrap();
        assert!((low[0] - 0.75 * 3f32.ln()).abs() < 1e-6);
        s.inject(&[2.; WIDTH], &[0., 4. * 3f32.ln(), -4. * 3f32.ln(), 0.])
            .unwrap();
        let mut logits = vec![0.; WIDTH * STREAMS];
        logits[WIDTH + 1] = 3f32.ln();
        let y = s.read(&logits).unwrap();
        assert_eq!(y[0], 2.);
        assert_eq!(y[1], 2.3125);
        assert_eq!(s.rows()[2 * WIDTH], 3.);
    }

    #[test]
    fn overflow_in_last_stream_does_not_commit_earlier_updates() {
        let mut s = Streams::expand(&[0.; WIDTH]).unwrap();
        assert_eq!(
            s.inject(&[f32::MAX; WIDTH], &[0., 0., 0., 4.]),
            Err(Error::NonFinite)
        );
        assert!(s.rows().iter().all(|&x| x == 0.));
        assert_eq!(s.read(&[0.; WIDTH]), Err(Error::Shape));
    }
}
