#![cfg(target_os = "macos")]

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
