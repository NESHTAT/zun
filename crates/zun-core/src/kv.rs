//! Fixed-budget FP32 keys and values for one attention layer and sequence.
use crate::backend::cpu::{Attention, AttentionError, RelativeBias};

#[derive(Debug, PartialEq, Eq)]
pub enum CacheError {
    InvalidLayout,
    BudgetExceeded,
    Allocation,
    ShapeMismatch,
    ContextFull,
}

/// Physical layout after a successful append. `first` is the oldest live slot.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Slots {
    pub written: usize,
    pub first: usize,
    pub count: usize,
    pub capacity: usize,
}

/// Shared indexing policy for the CPU reference and Metal dispatches.
pub struct Cursor {
    capacity: usize,
    context: usize,
    position: usize,
}

impl Cursor {
    pub fn new(context: usize, window: Option<usize>) -> Result<Self, CacheError> {
        let capacity = window.unwrap_or(context).min(context);
        if capacity == 0 {
            return Err(CacheError::InvalidLayout);
        }
        Ok(Self {
            capacity,
            context,
            position: 0,
        })
    }

    pub fn advance(&mut self) -> Result<Slots, CacheError> {
        let slots = Self::at(self.context, self.capacity, self.position)?;
        self.position += 1;
        Ok(slots)
    }

    pub(crate) fn at(context: usize, capacity: usize, position: usize) -> Result<Slots, CacheError> {
        if position >= context {
            return Err(CacheError::ContextFull);
        }
        let count = (position + 1).min(capacity);
        Ok(Slots {
            written: position % capacity,
            first: (position + 1 - count) % capacity,
            count,
            capacity,
        })
    }

    pub fn reset(&mut self) {
        self.position = 0;
    }
}

pub struct KvCache {
    cursor: Cursor,
    window: Option<usize>,
    groups: usize,
    width: usize,
    stride: usize,
    keys: Vec<f32>,
    values: Vec<f32>,
    first: usize,
}

impl KvCache {
    /// Reserve storage once. The budget covers both arrays, not decode scratch.
    pub fn new(
        context: usize,
        window: Option<usize>,
        groups: usize,
        width: usize,
        budget_bytes: usize,
    ) -> Result<Self, CacheError> {
        let cursor = Cursor::new(context, window)?;
        let stride = groups
            .checked_mul(width)
            .filter(|&n| n > 0)
            .ok_or(CacheError::InvalidLayout)?;
        let elements = stride
            .checked_mul(cursor.capacity)
            .ok_or(CacheError::InvalidLayout)?;
        let bytes = elements
            .checked_mul(2 * size_of::<f32>())
            .ok_or(CacheError::InvalidLayout)?;
        if bytes > budget_bytes {
            return Err(CacheError::BudgetExceeded);
        }
        let reserve = || {
            let mut storage = Vec::new();
            storage
                .try_reserve_exact(elements)
                .map_err(|_| CacheError::Allocation)?;
            Ok(storage)
        };
        Ok(Self {
            cursor,
            window,
            groups,
            width,
            stride,
            keys: reserve()?,
            values: reserve()?,
            first: 0,
        })
    }

    pub fn append(&mut self, key: &[f32], value: &[f32]) -> Result<Slots, CacheError> {
        if key.len() != self.stride || value.len() != self.stride {
            return Err(CacheError::ShapeMismatch);
        }
        let slots = self.cursor.advance()?;
        let offset = slots.written * self.stride;
        for (buffer, data) in [(&mut self.keys, key), (&mut self.values, value)] {
            if offset == buffer.len() {
                buffer.extend_from_slice(data);
            } else {
                buffer[offset..offset + self.stride].copy_from_slice(data);
            }
        }
        self.first = slots.first;
        Ok(slots)
    }

    pub fn decode(&self, query: &[f32], sinks: &[f32], output: &mut [f32]) -> Result<(), AttentionError> {
        self.decode_with_bias(query, sinks, None, output)
    }

    pub fn decode_with_bias(
        &self,
        query: &[f32],
        sinks: &[f32],
        bias: Option<RelativeBias<'_>>,
        output: &mut [f32],
    ) -> Result<(), AttentionError> {
        Attention {
            width: self.width,
            groups: self.groups,
            window: self.window,
            keys: &self.keys,
            values: &self.values,
            sinks,
        }
        .decode_from(self.first, query, bias, output)
    }

    /// Invalidate the history without reallocating the backing arrays.
    pub fn reset(&mut self) {
        self.cursor.reset();
        self.first = 0;
        self.keys.clear();
        self.values.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inkling_window_wraps_without_moving_or_growing_storage() {
        let mut cache = KvCache::new(2051, Some(1024), 1, 1, 8192).unwrap();
        let initial = (cache.keys.as_ptr(), cache.values.as_ptr());
        for t in 0usize..2051 {
            let slots = cache.append(&[0.], &[t as f32]).unwrap();
            let oldest = (t + 1).saturating_sub(1024usize);
            assert_eq!(slots.written, t % 1024);
            assert_eq!(cache.values[slots.first], oldest as f32);
            assert_eq!(slots.count, t + 1 - oldest);
            if matches!(t, 0 | 1023 | 1024 | 2050) {
                let mut out = [0.];
                cache.decode(&[1.], &[0.], &mut out).unwrap();
                let total: usize = (oldest..=t).sum();
                assert_eq!(out[0], total as f32 / (slots.count + 1) as f32);
            }
        }
        assert_eq!(initial, (cache.keys.as_ptr(), cache.values.as_ptr()));
        assert_eq!(cache.append(&[1.], &[1.]), Err(CacheError::ContextFull));
    }

    #[test]
    fn full_cache_rejects_bad_rows_and_preserves_history_until_reset() {
        let mut cache = KvCache::new(2, None, 1, 1, 16).unwrap();
        assert_eq!(cache.append(&[1.], &[]), Err(CacheError::ShapeMismatch));
        assert_eq!(cache.append(&[0.], &[3.]).unwrap().written, 0);
        assert_eq!(cache.append(&[0.], &[6.]).unwrap().written, 1);
        assert_eq!(cache.append(&[0.], &[99.]), Err(CacheError::ContextFull));
        let mut out = [0.];
        cache.decode(&[1.], &[0.], &mut out).unwrap();
        assert_eq!(out, [3.]);
        cache.reset();
        assert!(cache.decode(&[1.], &[0.], &mut out).is_err());
        cache.append(&[0.], &[8.]).unwrap();
        cache.decode(&[1.], &[0.], &mut out).unwrap();
        assert_eq!(out, [4.]);
    }

    #[test]
    fn capacity_and_budget_checked_before_allocation() {
        assert!(matches!(
            KvCache::new(4096, None, 8, 128, 8192),
            Err(CacheError::BudgetExceeded)
        ));
        assert!(matches!(
            KvCache::new(usize::MAX, None, 8, 128, usize::MAX),
            Err(CacheError::InvalidLayout)
        ));
        assert!(Cursor::new(1, Some(0)).is_err());
        let mut one = Cursor::new(3, Some(1)).unwrap();
        for _ in 0..3 {
            assert_eq!(
                one.advance().unwrap(),
                Slots {
                    written: 0,
                    first: 0,
                    count: 1,
                    capacity: 1
                }
            );
        }
    }
}
