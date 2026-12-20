//! State planning and CPU references for one Qwen4 35B-A3B text sequence.
pub mod delta;
pub mod embedding;
pub mod generation;
pub mod layer;
pub mod moe;
pub mod ple;
pub mod residual;
pub mod sparse;
use serde::Serialize;
use zun_model::Qwen4Layout;

#[derive(Debug, Serialize)]
pub struct Span {
    pub offset: u64,
    pub bytes: u64,
}

#[derive(Debug, Serialize)]
#[serde(tag = "mixer", rename_all = "snake_case")]
pub enum Visit {
    DeltaNet {
        layer: usize,
        recurrent: Span,
        convolution: Span,
    },
    SparseAttention {
        layer: usize,
        keys: Span,
        values: Span,
        index: Span,
    },
}

#[derive(Debug, Default, Serialize)]
pub struct StateBytes {
    pub recurrent: u64,
    pub convolution: u64,
    pub kv: u64,
    pub index: u64,
}

#[derive(Debug, Serialize)]
pub struct Schedule {
    pub context: u32,
    pub state_bytes: u64,
    pub breakdown: StateBytes,
    pub visits: Vec<Visit>,
}

impl Schedule {
    pub fn new(layout: &Qwen4Layout, context: u32) -> Option<Self> {
        Self::build(layout.sparse_layers(), context)
    }

    fn build(sparse: &[usize; 10], context: u32) -> Option<Self> {
        if !(1..=131072).contains(&context) {
            return None;
        }
        let mut state_bytes = 0;
        let mut breakdown = StateBytes::default();
        let mut visits = Vec::with_capacity(40);
        // All lengths are multiples of 512, even at context 1. The maximum
        // arena (128K positions) fits in 4 GiB; use u64 throughout.
        let mut reserve = |bytes: u64, subtotal: &mut u64| {
            let offset = state_bytes;
            state_bytes += bytes;
            *subtotal += bytes;
            Span { offset, bytes }
        };
        for layer in 0..40 {
            visits.push(if sparse.contains(&layer) {
                let rows = u64::from(context);
                // FP16 KV for all positions. The index selection budget is
                // not an eviction policy; allow an uncompressed FP32 key.
                Visit::SparseAttention {
                    layer,
                    keys: reserve(rows * 2 * 256 * 2, &mut breakdown.kv),
                    values: reserve(rows * 2 * 256 * 2, &mut breakdown.kv),
                    index: reserve(rows * 128 * 4, &mut breakdown.index),
                }
            } else {
                Visit::DeltaNet {
                    layer,
                    recurrent: reserve(delta::MATRIX_LEN as u64 * 4, &mut breakdown.recurrent),
                    convolution: reserve(delta::HISTORY_LEN as u64 * 4, &mut breakdown.convolution),
                }
            });
        }
        Some(Self {
            context,
            state_bytes,
            breakdown,
            visits,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn independent_ranges_cover_state_without_aliasing() {
        let sparse = [3, 7, 11, 15, 19, 23, 27, 31, 35, 39];
        assert!(Schedule::build(&sparse, 0).is_none());
        assert!(Schedule::build(&sparse, 131073).is_none());
        for context in [1, 2049, 4096, 131072] {
            let plan = Schedule::build(&sparse, context).unwrap();
            let mut cursor = 0;
            let mut check = |span: Span| {
                assert_eq!(span.offset, cursor);
                assert!(span.offset.is_multiple_of(512) && span.bytes > 0);
                cursor += span.bytes;
            };
            for (i, visit) in plan.visits.into_iter().enumerate() {
                match visit {
                    Visit::DeltaNet {
                        layer,
                        recurrent,
                        convolution,
                    } => {
                        assert_eq!(i, layer);
                        assert_ne!(i % 4, 3);
                        check(recurrent);
                        check(convolution);
                    }
                    Visit::SparseAttention {
                        layer,
                        keys,
                        values,
                        index,
                    } => {
                        assert_eq!(i, layer);
                        assert_eq!(i % 4, 3);
                        assert_eq!(keys.bytes, values.bytes);
                        check(keys);
                        check(values);
                        check(index);
                    }
                }
            }
            assert_eq!(cursor, 65_863_680 + u64::from(context) * 25_600);
            assert_eq!(cursor, plan.state_bytes);
            let b = plan.breakdown;
            assert_eq!(cursor, b.recurrent + b.convolution + b.kv + b.index);
        }
    }
}
