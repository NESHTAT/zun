//! Borrowed views of one token's Inkling Mini attention projections.

pub struct KvInput<'a> {
    pub states: &'a [f32; 1024],
    pub taps: Option<&'a [f32; 32]>,
}

pub struct AttentionInput<'a> {
    pub query: &'a [f32; 3072],
    pub gate: &'a [f32; 3072],
    pub relative: &'a [f32; 384],
    pub sinks: &'a [f32; 24],
    pub key: KvInput<'a>,
    pub value: KvInput<'a>,
}

impl<'a> AttentionInput<'a> {
    /// Local layers carry both state vectors at the end of one projection.
    pub fn local(row: &'a [f32]) -> Option<Self> {
        let (shared, tail) = row.split_at_checked(6552)?;
        let (key, value) = tail.split_first_chunk::<1024>()?;
        Self::assemble(
            shared,
            KvInput {
                states: key,
                taps: None,
            },
            KvInput {
                states: value.try_into().ok()?,
                taps: None,
            },
        )
    }

    /// Full layers supply separate K and V after their inverse basis transforms.
    pub fn full(row: &'a [f32], key: &'a [f32], value: &'a [f32]) -> Option<Self> {
        fn unpack(data: &[f32]) -> Option<KvInput<'_>> {
            let (states, taps) = data.split_first_chunk::<1024>()?;
            Some(KvInput {
                states,
                taps: Some(taps.try_into().ok()?),
            })
        }
        Self::assemble(row, unpack(key)?, unpack(value)?)
    }

    fn assemble(row: &'a [f32], key: KvInput<'a>, value: KvInput<'a>) -> Option<Self> {
        let (query, rest) = row.split_first_chunk()?;
        let (gate, rest) = rest.split_first_chunk()?;
        let (relative, sinks) = rest.split_first_chunk()?;
        Some(Self {
            query,
            gate,
            relative,
            sinks: sinks.try_into().ok()?,
            key,
            value,
        })
    }
}

#[test]
fn projection_boundaries_and_incompatible_layouts() {
    let data: Vec<_> = (0..8600).map(|i| i as f32).collect();
    let local = AttentionInput::local(&data).unwrap();
    assert_eq!(
        [
            local.query[3071],
            local.gate[0],
            local.relative[0],
            local.sinks[0],
            local.key.states[0],
            local.value.states[0]
        ],
        [3071., 3072., 6144., 6528., 6552., 7576.]
    );
    assert!(local.key.taps.is_none() && local.value.taps.is_none());
    let k = &data[..1056];
    let v = &data[1056..2112];
    let shared = &data[..6552];
    let full = AttentionInput::full(shared, k, v).unwrap();
    assert_eq!(full.key.taps.unwrap()[0], 1024.);
    assert_eq!(full.value.taps.unwrap()[31], 2111.);
    assert!(AttentionInput::local(&data[..8599]).is_none());
    assert!(AttentionInput::full(&data, k, v).is_none());
    assert!(AttentionInput::full(shared, k, &v[..1055]).is_none());
}
