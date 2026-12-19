//! Single-token CPU references for both Qwen4 mixer types and their MoE.
use super::{delta, moe, residual, sparse};
use crate::backend::cpu::{Int8Error, RouterError, hadamard32, int8_gemv, inverse_hadamard32};

const WIDTH: usize = 2048;
const STREAM_WIDTH: usize = 4 * WIDTH;

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    Projection(Int8Error),
    Residual(residual::Error),
    Delta(delta::Error),
    Sparse(sparse::Error),
    Router(RouterError),
    Experts(moe::ExpertError),
    InjectionShape,
    NonFinite,
}

#[derive(Clone, Copy)]
pub struct Linear<'a> {
    pub codes: &'a [u8],
    pub scales: &'a [u16],
    pub input_signs: &'a [i32],
    pub output_signs: &'a [i32],
}

impl Linear<'_> {
    fn apply(&self, input: &[f32], rows: usize) -> Result<Vec<f32>, Error> {
        let mut rotated = vec![0.; input.len()];
        hadamard32(input, self.input_signs, &mut rotated).map_err(Error::Projection)?;
        let mut projected = vec![0.; rows];
        int8_gemv(self.codes, self.scales, &rotated, &mut projected).map_err(Error::Projection)?;
        let mut output = vec![0.; rows];
        inverse_hadamard32(&projected, self.output_signs, &mut output).map_err(Error::Projection)?;
        if output.iter().any(|x| !x.is_finite()) {
            return Err(Error::NonFinite);
        }
        Ok(output)
    }
}

#[derive(Clone, Copy)]
pub struct Reader<'a> {
    pub norm_offsets: &'a [f32],
    pub down: Linear<'a>,
    pub up: Linear<'a>,
}

impl<'a> From<&'a zun_model::Qwen4Linear> for Linear<'a> {
    fn from(value: &'a zun_model::Qwen4Linear) -> Self {
        Self {
            codes: &value.codes,
            scales: &value.scales,
            input_signs: &value.input_signs,
            output_signs: &value.output_signs,
        }
    }
}

impl<'a> From<&'a zun_model::Qwen4Head> for Reader<'a> {
    fn from(head: &'a zun_model::Qwen4Head) -> Self {
        Self {
            norm_offsets: &head.norm_offsets,
            down: (&head.down).into(),
            up: (&head.up).into(),
        }
    }
}

impl Reader<'_> {
    /// Collapse the four streams before the vocabulary projection, without injection.
    pub fn read(&self, streams: &residual::Streams) -> Result<Vec<f32>, Error> {
        let norm = streams.normalized(self.norm_offsets).map_err(Error::Residual)?;
        self.combine(&norm)
    }

    fn combine(&self, norm: &residual::Streams) -> Result<Vec<f32>, Error> {
        let mut low = self.down.apply(norm.rows(), 256)?;
        residual::activate(&mut low).map_err(Error::Residual)?;
        let logits = self.up.apply(&low, STREAM_WIDTH)?;
        norm.read(&logits).map_err(Error::Residual)
    }
}

#[derive(Clone, Copy)]
pub struct Connection<'a> {
    pub norm_offsets: &'a [f32],
    pub down: Linear<'a>,
    pub up: Linear<'a>,
    pub injection_bf16: &'a [u16],
}

impl Connection<'_> {
    fn read(&self, streams: &residual::Streams) -> Result<(Vec<f32>, [f32; 4]), Error> {
        if self.injection_bf16.len() != 4 * STREAM_WIDTH {
            return Err(Error::InjectionShape);
        }
        let norm = streams.normalized(self.norm_offsets).map_err(Error::Residual)?;
        let mut gates = [0.; 4];
        for (g, row) in gates
            .iter_mut()
            .zip(self.injection_bf16.as_chunks::<STREAM_WIDTH>().0)
        {
            *g = row
                .iter()
                .zip(norm.rows())
                .map(|(&w, &x)| f64::from(f32::from_bits(u32::from(w) << 16)) * f64::from(x))
                .sum::<f64>() as f32;
            if !g.is_finite() {
                return Err(Error::NonFinite);
            }
        }
        let reader = Reader {
            norm_offsets: self.norm_offsets,
            down: self.down,
            up: self.up,
        };
        Ok((reader.combine(&norm)?, gates))
    }
}

impl From<sparse::Error> for Error {
    fn from(error: sparse::Error) -> Self {
        Self::Sparse(error)
    }
}

pub type DeltaLayer<'a> = Layer<'a, delta::Parameters<'a>>;
pub type SparseLayer<'a> = Layer<'a, sparse::Parameters<'a>>;

pub struct Layer<'a, P> {
    pub mixer: Connection<'a>,
    pub input: Linear<'a>,
    pub parameters: P,
    pub output: Linear<'a>,
    pub mlp: Connection<'a>,
    pub router: moe::Projection<'a>,
    pub gate: moe::Projection<'a>,
    pub shared: moe::Expert<'a>,
}

impl DeltaLayer<'_> {
    /// Stage both residual writes and recurrence until all nine experts succeed.
    pub fn step<'a>(
        &self,
        streams: &mut residual::Streams,
        state: &mut delta::State,
        lookup: impl FnMut(usize) -> Option<moe::Expert<'a>>,
    ) -> Result<moe::Routing, Error> {
        let (x, gates) = self.mixer.read(streams)?;
        let projected = self.input.apply(&x, delta::INPUT)?;
        let mut next = state.clone();
        let mut y = vec![0.; delta::OUTPUT];
        next.step(&projected, &self.parameters, &mut y)
            .map_err(Error::Delta)?;
        let routing = self.finish(streams, &y, &gates, lookup)?;
        *state = next;
        Ok(routing)
    }
}

impl SparseLayer<'_> {
    pub fn step<'a>(
        &self,
        streams: &mut residual::Streams,
        state: &mut sparse::State,
        lookup: impl FnMut(usize) -> Option<moe::Expert<'a>>,
    ) -> Result<moe::Routing, Error> {
        let (x, gates) = self.mixer.read(streams)?;
        let projected = self.input.apply(&x, sparse::INPUT)?;
        state.step(&projected, &self.parameters, |y| {
            self.finish(streams, y, &gates, lookup)
        })
    }
}

impl<P> Layer<'_, P> {
    fn finish<'a>(
        &self,
        streams: &mut residual::Streams,
        y: &[f32],
        gates: &[f32; 4],
        lookup: impl FnMut(usize) -> Option<moe::Expert<'a>>,
    ) -> Result<moe::Routing, Error> {
        let mut staged = streams.clone();
        staged
            .inject(&self.output.apply(y, WIDTH)?, gates)
            .map_err(Error::Residual)?;
        let (x, gates) = self.mlp.read(&staged)?;
        let routing = moe::route(&x, self.router, self.gate).map_err(Error::Router)?;
        let update = routing
            .evaluate(&x, lookup, &self.shared)
            .map_err(Error::Experts)?;
        staged.inject(&update, &gates).map_err(Error::Residual)?;
        *streams = staged;
        Ok(routing)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "set ZUN_QWEN4_DIR; isolated CPU reader with synthetic input"]
    fn local_residual_head() {
        let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
        let head =
            zun_model::Qwen4Head::open(dir.parent().unwrap(), dir.file_name().unwrap().to_str().unwrap())
                .unwrap();
        let reader = Reader::from(&head);
        let input = std::array::from_fn::<_, WIDTH, _>(|i| (i % 31) as f32 - 15.);
        let streams = residual::Streams::expand(&input).unwrap();
        let out = reader.read(&streams).unwrap();
        assert_eq!(out.len(), WIDTH);
        assert!(out.iter().all(|v| v.is_finite()));
        assert!(out.iter().skip(15).step_by(31).all(|&v| v == 0.));
        // Separate f64 butterfly reference for the two Mirai-M fixtures.
        let expected = [-3.2959603313, -2.7197857336, -5.3350657983, -7.8191288067];
        for (i, value) in [0, 255, 1024, 2047].into_iter().zip(expected) {
            assert!((f64::from(out[i]) - value).abs() < 1e-5);
        }
        let l1: f64 = out.iter().map(|v| f64::from(v.abs())).sum();
        assert!((l1 - 3531.249139381834).abs() < 0.001);
        println!("reader L1: {l1}");
    }

    #[test]
    fn final_reader_gates_only_projected_channels() {
        let signs = [1; STREAM_WIDTH];
        let scales = vec![0x3f80; STREAM_WIDTH * 256 / 64];
        let mut down = vec![128; STREAM_WIDTH * 256];
        let mut up = down.clone();
        for i in 0..256 {
            down[i * STREAM_WIDTH + i] = 129;
            up[i * 256 + i] = 129;
        }
        let head = Reader {
            norm_offsets: &[0.; STREAM_WIDTH],
            down: Linear {
                codes: &down,
                scales: &scales,
                input_signs: &signs,
                output_signs: &signs[..256],
            },
            up: Linear {
                codes: &up,
                scales: &scales,
                input_signs: &signs[..256],
                output_signs: &signs,
            },
        };
        let streams = residual::Streams::expand(&[2.; WIDTH]).unwrap();
        let out = head.read(&streams).unwrap();
        assert_eq!(out.len(), WIDTH);
        let x = 2. / 4.000001_f64.sqrt();
        let gate = x / 4. / (1. + (-x / 4.).exp());
        for (i, &v) in out.iter().enumerate() {
            let first = if i < 256 { 1. / (1. + (-gate).exp()) } else { 0.5 };
            assert!((f64::from(v) - x * (first + 1.5) / 4.).abs() < 1e-6);
        }
    }

    #[test]
    fn full_size_layer_commits_only_after_moe() {
        let signs = vec![1; delta::INPUT];
        let scales = vec![0x3f80; delta::INPUT * WIDTH / 64];
        let blank = vec![128; STREAM_WIDTH * 256];
        let connection = Connection {
            norm_offsets: &[0.; STREAM_WIDTH],
            down: Linear {
                codes: &blank,
                scales: &scales[..blank.len() / 64],
                input_signs: &signs[..STREAM_WIDTH],
                output_signs: &signs[..256],
            },
            up: Linear {
                codes: &blank,
                scales: &scales[..blank.len() / 64],
                input_signs: &signs[..256],
                output_signs: &signs[..STREAM_WIDTH],
            },
            injection_bf16: &[0; 4 * STREAM_WIDTH],
        };
        // A constant embedding projects to a single nonzero Q, K and V channel.
        let mut input = vec![128; delta::INPUT * WIDTH];
        for start in [0, 2048, 4096] {
            for row in start..start + 32 {
                input[row * WIDTH] = 129;
            }
        }
        let mut output = vec![128; WIDTH * delta::OUTPUT];
        for i in 0..WIDTH {
            output[i * delta::OUTPUT + i] = 129;
        }
        let mut filter = vec![0.; 8192 * 4];
        for row in filter.as_chunks_mut::<4>().0 {
            row[3] = 1.;
        }
        // Both expert projections are truncated identities, with a duplicated gate.
        let mut up = vec![0; WIDTH * 512];
        let mut down = vec![0; WIDTH * 256];
        for i in 0..512 {
            for row in [i, i + 512] {
                up[row * WIDTH / 2 + i / 2] = 1 << (4 * (i % 2));
            }
            down[i * 256 + i / 2] = 1 << (4 * (i % 2));
        }
        let zeros = vec![0; up.len() / 64];
        let expert = || moe::Expert {
            up: moe::Affine {
                codes: &up,
                scales: &scales[..up.len() / 32],
                zeros: &zeros,
                input_signs: &signs[..WIDTH],
                output_signs: &signs[..1024],
            },
            down: moe::Affine {
                codes: &down,
                scales: &scales[..down.len() / 32],
                zeros: &zeros[..down.len() / 64],
                input_signs: &signs[..512],
                output_signs: &signs[..WIDTH],
            },
        };
        let layer = DeltaLayer {
            mixer: connection,
            input: Linear {
                codes: &input,
                scales: &vec![0x3d00; input.len() / 64],
                input_signs: &signs[..WIDTH],
                output_signs: &signs,
            },
            parameters: delta::Parameters {
                filter: &filter,
                log_rate: &[0.; 32],
                time_bias: &[0.; 32],
                scale: &[1.; 128],
            },
            output: Linear {
                codes: &output,
                scales: &scales[..output.len() / 64],
                input_signs: &signs[..delta::OUTPUT],
                output_signs: &signs[..WIDTH],
            },
            mlp: connection,
            router: moe::Projection {
                weights: &vec![0; 256 * WIDTH],
                signs: &signs[..WIDTH],
            },
            gate: moe::Projection {
                weights: &[0; WIDTH],
                signs: &signs[..WIDTH],
            },
            shared: expert(),
        };
        let mut streams = residual::Streams::expand(&[1.; WIDTH]).unwrap();
        let mut state = delta::State::default();
        assert!(matches!(
            layer.step(&mut streams, &mut state, |_| None),
            Err(Error::Experts(moe::ExpertError::Missing))
        ));
        assert!(streams.rows().iter().all(|&x| x == 1.));
        let (matrix, history) = state.buffers();
        assert!(matrix.iter().chain(history).all(|&x| x == 0.));
        let routes = layer.step(&mut streams, &mut state, |_| Some(expert())).unwrap();
        assert_eq!(
            routes.selected.each_ref().map(|r| r.expert),
            [0, 1, 2, 3, 4, 5, 6, 7]
        );
        // Scalar solution of the one-channel recurrence and the second RMS read.
        let x = 0.5 / 1.000001_f64.sqrt();
        let v = x / (1. + (-x).exp());
        let y = 0.5 * v * v * v / (v * v + 1e-6) / 128f64.sqrt();
        let first = 1. + 0.5 * y / (y * y / 128. + 1e-6).sqrt();
        let rms = ((first * first + 2047.) / 2048. + 1e-6).sqrt();
        for (i, &actual) in streams.rows().iter().enumerate() {
            let channel = i % WIDTH;
            let base = if channel == 0 { first } else { 1. };
            let z = 0.5 * base / rms;
            let expected = if channel < 512 {
                base + 1.5 * z * z / (1. + (-z).exp())
            } else {
                base
            };
            assert!(
                (f64::from(actual) - expected).abs() < 1e-5,
                "{i}: {actual} vs {expected}"
            );
        }
        assert!(state.buffers().0[0] > 0.);

        // The first sparse row has one visible value per KV group. The first
        // eight heads share group zero and the zero gate halves its value.
        let mut packed = vec![128; sparse::INPUT * WIDTH];
        for i in 4608..4640 {
            packed[i * WIDTH] = 129;
        }
        let attention = SparseLayer {
            mixer: connection,
            input: Linear {
                codes: &packed,
                scales: &layer.input.scales[..packed.len() / 64],
                input_signs: &signs[..WIDTH],
                output_signs: &signs[..sparse::INPUT],
            },
            parameters: sparse::Parameters {
                query: &[0.; 256],
                key: &[0.; 256],
                index_query: &[0.; 128],
                index_key: &[0.; 128],
            },
            output: layer.output,
            mlp: connection,
            router: layer.router,
            gate: layer.gate,
            shared: expert(),
        };
        let mut cache = sparse::State::default();
        let mut streams = residual::Streams::expand(&[1.; WIDTH]).unwrap();
        attention
            .step(&mut streams, &mut cache, |_| Some(expert()))
            .unwrap();
        assert_eq!(cache.positions(), 1);
        let first = 1. + 0.5 * x;
        let rms = ((8. * first * first + 2040.) / 2048. + 1e-6).sqrt();
        for (i, &actual) in streams.rows().iter().enumerate() {
            let channel = i % WIDTH;
            let base = if channel.is_multiple_of(256) { first } else { 1. };
            let z = 0.5 * base / rms;
            let expected = if channel < 512 {
                base + 1.5 * z * z / (1. + (-z).exp())
            } else {
                base
            };
            assert!(
                (f64::from(actual) - expected).abs() < 1e-5,
                "{i}: {actual} vs {expected}"
            );
        }
    }
}
