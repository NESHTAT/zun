//! One Qwen4 token: BF16 routing projections and combination of expert outputs.
use crate::backend::cpu::{Int4Error, Route, RouterError, hadamard32, int4_gemv, inverse_hadamard32};

const WIDTH: usize = 2048;
const EXPERTS: usize = 256;
const ACTIVE: usize = 8;
const HIDDEN: usize = 512;

/// One expert's packed projection, with bank-wide input signs.
pub struct Affine<'a> {
    pub codes: &'a [u8],
    pub scales: &'a [u16],
    pub zeros: &'a [u8],
    pub input_signs: &'a [i32],
    pub output_signs: &'a [i32],
}

pub struct Expert<'a> {
    pub up: Affine<'a>,
    pub down: Affine<'a>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum ExpertError {
    Missing,
    Matrix(Int4Error),
    InvalidSigns,
    NonFinite,
    Routing(RouterError),
}

impl Affine<'_> {
    fn apply(&self, x: &[f32], rows: usize) -> Result<Vec<f32>, ExpertError> {
        let mut rotated = vec![0.; x.len()];
        hadamard32(x, self.input_signs, &mut rotated).map_err(|_| ExpertError::InvalidSigns)?;
        let mut projected = vec![0.; rows];
        int4_gemv(self.codes, self.scales, self.zeros, &rotated, &mut projected)
            .map_err(ExpertError::Matrix)?;
        let mut result = vec![0.; rows];
        inverse_hadamard32(&projected, self.output_signs, &mut result)
            .map_err(|_| ExpertError::InvalidSigns)?;
        if result.iter().any(|x| !x.is_finite()) {
            return Err(ExpertError::NonFinite);
        }
        Ok(result)
    }
}

impl Expert<'_> {
    pub fn evaluate(&self, input: &[f32]) -> Result<Vec<f32>, ExpertError> {
        if input.len() != WIDTH {
            return Err(ExpertError::Matrix(Int4Error::Shape));
        }
        let mut activation = self.up.apply(input, 2 * HIDDEN)?;
        let (up, gate) = activation.split_at_mut(HIDDEN);
        for (x, &g) in up.iter_mut().zip(gate.iter()) {
            let g = f64::from(g);
            *x = (f64::from(*x) * g / (1. + (-g).exp())) as f32;
        }
        self.down.apply(up, WIDTH)
    }
}

#[derive(Clone, Copy)]
pub struct Projection<'a> {
    pub weights: &'a [u16],
    pub signs: &'a [i32],
}

pub struct Routing {
    pub selected: [Route; ACTIVE],
    pub shared: f32,
}

fn project<const N: usize>(input: &[f32], p: Projection<'_>) -> Result<[f64; N], RouterError> {
    if input.len() != WIDTH || p.weights.len() != WIDTH * N || p.signs.len() != WIDTH {
        return Err(RouterError::Shape);
    }
    let mut x = [0.; WIDTH];
    hadamard32(input, p.signs, &mut x).map_err(|_| RouterError::InvalidSigns)?;
    let mut logits = [0.; N];
    for (row, dst) in p.weights.as_chunks::<WIDTH>().0.iter().zip(&mut logits) {
        *dst = row
            .iter()
            .zip(&x)
            .map(|(&w, &v)| f64::from(f32::from_bits(u32::from(w) << 16)) * f64::from(v))
            .sum::<f64>();
        if !dst.is_finite() {
            return Err(RouterError::NonFinite);
        }
    }
    Ok(logits)
}

pub fn route(input: &[f32], router: Projection<'_>, gate: Projection<'_>) -> Result<Routing, RouterError> {
    let [g] = project(input, gate)?;
    let scores = project::<EXPERTS>(input, router)?;
    Ok(select(scores, g))
}

pub(super) fn select(scores: [f64; EXPERTS], g: f64) -> Routing {
    let mut ids: [usize; EXPERTS] = std::array::from_fn(|i| i);
    ids.sort_unstable_by(|&a, &b| scores[b].partial_cmp(&scores[a]).unwrap().then(a.cmp(&b)));
    let peak = scores[ids[0]];
    let mass = ids[..ACTIVE]
        .iter()
        .map(|&i| (scores[i] - peak).exp())
        .sum::<f64>();
    Routing {
        selected: std::array::from_fn(|i| Route {
            expert: ids[i],
            weight: ((scores[ids[i]] - peak).exp() / mass) as f32,
        }),
        shared: (1. / (1. + (-g).exp())) as f32,
    }
}

impl Routing {
    /// Fetch only selected rows. No dense copy of the expert bank is needed.
    pub fn evaluate<'a>(
        &self,
        input: &[f32],
        mut lookup: impl FnMut(usize) -> Option<Expert<'a>>,
        shared: &Expert<'_>,
    ) -> Result<Vec<f32>, ExpertError> {
        let mut rows = Vec::with_capacity(ACTIVE * WIDTH);
        for route in &self.selected {
            let expert = lookup(route.expert).ok_or(ExpertError::Missing)?;
            rows.extend(expert.evaluate(input)?);
        }
        self.mix(&rows, &shared.evaluate(input)?)
            .map_err(ExpertError::Routing)
    }

    /// Eight rows in `selected` order and one independently gated shared row.
    pub fn mix(&self, rows: &[f32], shared: &[f32]) -> Result<Vec<f32>, RouterError> {
        if rows.len() != ACTIVE * WIDTH || shared.len() != WIDTH {
            return Err(RouterError::Shape);
        }
        let mut sum: Vec<_> = shared
            .iter()
            .map(|&x| f64::from(x) * f64::from(self.shared))
            .collect();
        for (row, route) in rows.as_chunks::<WIDTH>().0.iter().zip(&self.selected) {
            for (dst, &x) in sum.iter_mut().zip(row) {
                *dst += f64::from(route.weight) * f64::from(x);
            }
        }
        sum.into_iter()
            .map(|x| {
                let y = x as f32;
                y.is_finite().then_some(y).ok_or(RouterError::NonFinite)
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packed_experts_round_trip_signed_basis_and_mix_only_selected_ids() {
        // Identity in the transformed basis: duplicate the first 512 inputs
        // into both halves, then pad the activated vector to 2048 channels.
        let mut a = vec![0x77; WIDTH * HIDDEN];
        let mut b = vec![0x77; WIDTH * HIDDEN / 2];
        for i in 0..HIDDEN {
            for row in [i, i + HIDDEN] {
                a[row * WIDTH / 2 + i / 2] += 1 << (4 * (i % 2));
            }
            b[i * HIDDEN / 2 + i / 2] += 1 << (4 * (i % 2));
        }
        let scales = vec![0x3f80; WIDTH * HIDDEN / 32];
        let zeros = vec![0x77; scales.len() / 2];
        // Opposite signs on the gate half detect swapping value and gate.
        let signs: [i32; 2 * HIDDEN] = std::array::from_fn(|i| if i < HIDDEN { -1 } else { 1 });
        let make = || Expert {
            up: Affine {
                codes: &a,
                scales: &scales,
                zeros: &zeros,
                input_signs: &[-1; WIDTH],
                output_signs: &signs,
            },
            down: Affine {
                codes: &b,
                scales: &scales[..scales.len() / 2],
                zeros: &zeros[..zeros.len() / 2],
                input_signs: &[1; HIDDEN],
                output_signs: &[1; WIDTH],
            },
        };
        let plan = Routing {
            selected: std::array::from_fn(|i| Route {
                expert: 255 - i,
                weight: 0.125,
            }),
            shared: 0.5,
        };
        let mut input = [0.; WIDTH];
        input[511] = -2.;
        let mut seen = Vec::new();
        let out = plan
            .evaluate(
                &input,
                |id| {
                    seen.push(id);
                    Some(make())
                },
                &make(),
            )
            .unwrap();
        assert_eq!(seen, [255, 254, 253, 252, 251, 250, 249, 248]);
        for (i, y) in out.into_iter().enumerate() {
            let expected = if i == 511 { -6. / (1. + (-2f64).exp()) } else { 0. };
            assert!((f64::from(y) - expected).abs() < 1e-6);
        }
        assert_eq!(
            plan.evaluate(&input, |_| None, &make()),
            Err(ExpertError::Missing)
        );
    }

    #[test]
    fn signed_projections_and_shared_gate_are_independent() {
        let mut x = [0.; WIDTH];
        x[0] = 32f32.sqrt();
        let mut weights = vec![0; WIDTH * EXPERTS];
        weights[255 * WIDTH] = 0x3f80; // BF16 1
        let mut gate = [0; WIDTH];
        gate[0] = 0x3f80;
        let plan = route(
            &x,
            Projection {
                weights: &weights,
                signs: &[1; WIDTH],
            },
            Projection {
                weights: &gate,
                signs: &[-1; WIDTH],
            },
        )
        .unwrap();
        assert_eq!(
            plan.selected.each_ref().map(|r| r.expert),
            [255, 0, 1, 2, 3, 4, 5, 6]
        );
        let e = std::f64::consts::E;
        let mut rows = vec![0.; WIDTH * ACTIVE];
        rows[0] = 2.;
        let y = plan.mix(&rows, &[1.; WIDTH]).unwrap();
        assert!((f64::from(y[0]) - (2. * e / (e + 7.) + 1. / (1. + e))).abs() < 1e-6);
        assert!((f64::from(y[1]) - 1. / (1. + e)).abs() < 1e-6);
        rows[WIDTH] = f32::NAN;
        assert_eq!(plan.mix(&rows, &[0.; WIDTH]), Err(RouterError::NonFinite));
    }

    #[test]
    fn rejects_bad_projection_before_ranking() {
        let mut w = [0; WIDTH];
        w[WIDTH - 1] = 0x7f80;
        for (sign, error) in [(0, RouterError::InvalidSigns), (1, RouterError::NonFinite)] {
            assert_eq!(
                project::<1>(
                    &[0.; WIDTH],
                    Projection {
                        weights: &w,
                        signs: &[sign; WIDTH]
                    }
                ),
                Err(error)
            );
        }
    }
}
