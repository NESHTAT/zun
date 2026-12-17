#![cfg(target_os = "macos")]

#[path = "support/checkpoint.rs"]
pub mod checkpoint;
mod support;
use serde_json::json;
use zun_core::backend::cpu::Attention;

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn grouped_decode_matches_reference() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut seed = 42u32;
    let mut sample = |len| {
        (0..len)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                (seed >> 8) as f32 / 8388608. - 1.
            })
            .collect::<Vec<_>>()
    };
    for (heads, groups, tokens, window) in [(3, 1, 1, Some(1024)), (24, 8, 17, None), (24, 8, 17, Some(5))] {
        let width = 128;
        let query = sample(heads * width);
        let keys = sample(tokens * groups * width);
        let values = sample(keys.len());
        let mut sinks = sample(heads);
        sinks[0] = 1000.;
        let mut y = vec![0.; query.len()];
        Attention {
            width,
            groups,
            window,
            keys: &keys,
            values: &values,
            sinks: &sinks,
        }
        .decode(&query, &mut y)
        .unwrap();
        expected.push(y);
        cases.push(json!({"input":query,"vector":keys,"values":values,"sinks":sinks,
                          "width":width,"groups":groups,"window":window}));
    }
    compare(cases, expected);
}

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn cached_decode_matches_fresh_history() {
    cached(false);
}

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn relative_decode_matches_fresh_history() {
    cached(true);
}

fn cached(biased: bool) {
    use zun_core::backend::cpu::RelativeBias;
    use zun_core::kv::KvCache;

    let (width, groups, heads, steps) = (128, 8, 24, 11);
    let stride = width * groups;
    let mut seed = 91u32;
    let mut sample = |len| {
        (0..len)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                (seed >> 8) as f32 / 8388608. - 1.
            })
            .collect::<Vec<_>>()
    };
    let keys = sample(steps * stride);
    let values = sample(steps * stride);
    let sinks = sample(heads);
    let queries = sample(steps * heads * width);
    let fixture = biased
        .then(|| checkpoint::Checkpoint::open("ZUN_INKLING_FILE"))
        .flatten();
    for window in [Some(4), None] {
        let profiles = biased.then(|| {
            if let Some(file) = &fixture {
                let layer = if window.is_some() { 0 } else { 5 };
                let key = format!("decoder.transformer.layers.{layer}.mixer.body.relative_profiles");
                let (data, _) = file.read(&key, "F32", &[16, 1024], 0, 65536);
                data.as_chunks::<4>()
                    .0
                    .iter()
                    .map(|&b| f32::from_le_bytes(b))
                    .collect::<Vec<_>>()
            } else {
                sample(16384)
            }
        });
        let mut cache = KvCache::new(steps, window, groups, width, 1 << 20).unwrap();
        let mut cases = Vec::new();
        let mut expected = Vec::new();
        for (t, query) in queries.chunks_exact(heads * width).enumerate() {
            let end = (t + 1) * stride;
            let key = &keys[end - stride..end];
            let value = &values[end - stride..end];
            let slots = cache.append(key, value).unwrap();
            let states = profiles.as_ref().map(|_| {
                let mut v = sample(heads * 16);
                v[..16].fill(0.);
                v[16..32].fill(4.);
                v
            });
            let bias = states
                .as_ref()
                .zip(profiles.as_ref())
                .map(|(states, profiles)| RelativeBias { states, profiles });
            let mut reference = vec![0.; query.len()];
            let attention = Attention {
                width,
                groups,
                window,
                keys: &keys[..end],
                values: &values[..end],
                sinks: &sinks,
            };
            if let Some(b) = bias {
                attention.decode_relative(query, b, &mut reference).unwrap();
            } else {
                attention.decode(query, &mut reference).unwrap();
            }
            let mut cached = vec![0.; query.len()];
            cache.decode_with_bias(query, &sinks, bias, &mut cached).unwrap();
            assert_eq!(cached, reference);
            expected.push(reference);
            cases.push(json!({"input":query, "vector":key, "values":value, "sinks":sinks,
                "width":width, "groups":groups, "window":window,"relative":states,"profiles":profiles,"cache":{
                    "capacity":slots.capacity, "written":slots.written, "count":slots.count, "first":slots.first
                }
            }));
        }
        println!("KV window {window:?}, {steps} steps");
        compare(cases, expected);
    }
}

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn inkling_scaling_boundary() {
    use zun_core::backend::cpu::RelativeBias;
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut states = vec![0.; 16];
    states[0] = 1.;
    let mut profiles = vec![0.; 16384];
    profiles[0] = 4.;
    let mut q = vec![0.; 128];
    q[0] = 1.;
    let mut key = vec![0.; 128];
    key[0] = 6.;
    for (n, window) in [
        (8191, None),
        (8192, None),
        (8193, None),
        (16384, None),
        (8193, Some(1024)),
        (8193, Some(8193)),
    ] {
        let mut keys = vec![0.; n];
        let mut values = vec![0.; n];
        keys[n - 1] = 6.;
        values[n - 1] = 1.;
        let mut y = [0.];
        Attention {
            width: 1,
            groups: 1,
            window,
            keys: &keys,
            values: &values,
            sinks: &[0.],
        }
        .decode_relative(
            &[1.],
            RelativeBias {
                states: &states,
                profiles: &profiles,
            },
            &mut y,
        )
        .unwrap();
        // All previous scores and the sink are zero. The current score is
        // 10 before scaling, so its exponential grows linearly past the floor.
        let weight = 10_f64.exp()
            * if window.is_none() {
                n.max(8192) as f64 / 8192.
            } else {
                1.
            };
        assert_eq!(y[0], (weight / (weight + window.unwrap_or(n) as f64)) as f32);
        expected.push(vec![y[0]; 128]);
        cases.push(json!({"input":q,"vector":key,"values":vec![1.;128],"sinks":[0.],
            "width":128,"groups":1,"window":window,"zeroPrefix":n-1,"relative":states,"profiles":profiles}));
    }
    compare(cases, expected);
}

fn compare(cases: Vec<serde_json::Value>, expected: Vec<Vec<f32>>) {
    let actual = support::run("attention", zun_metal::ATTENTION, cases);
    assert_eq!(actual.len(), expected.len());
    let mut peak = 0f32;
    let mut count = 0;
    for (gpu, reference) in actual.iter().zip(expected) {
        assert_eq!(gpu.len(), reference.len());
        for (&a, b) in gpu.iter().zip(reference) {
            let error = (a - b).abs();
            assert!(error < 3e-6, "Metal {a}, CPU {b}");
            peak = peak.max(error);
            count += 1;
        }
    }
    println!("{count} attention values, maximum absolute error {peak:e}");
}
