#![cfg(target_os = "macos")]

mod support;
use serde_json::json;
use zun_core::backend::cpu;

#[test]
#[ignore = "requires a Metal device and Swift command line tools"]
fn packed_expert_projections() {
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut state = 17u32;
    let mut next = || {
        state = state.wrapping_mul(1664525).wrapping_add(1013904223);
        state >> 8
    };
    for (rows, width) in [(127, 16), (3, 496), (4, 512), (5, 528), (17, 1152), (19, 2304)] {
        let packed: Vec<_> = (0..rows * width / 2).map(|_| next() as u8).collect();
        let scales: Vec<_> = (0..rows * width / 16).map(|i| (i % 127) as u8).collect();
        let vector: Vec<_> = (0..width).map(|_| next() as f32 / 8388608. - 1.).collect();
        let global = 0.000091f32;
        let mut output = vec![0.; rows];
        cpu::nvfp4_gemv(&packed, &scales, global, &vector, &mut output).unwrap();
        expected.push(output);
        cases.push(json!({"width":width,"vector":vector,"packed":packed,"scales":scales,"global":global}));
    }
    compare(cases, expected);
}

fn compare(cases: Vec<serde_json::Value>, expected: Vec<Vec<f32>>) {
    let actual = support::run("nvfp4_gemv", zun_metal::NVFP4_GEMV, cases);
    assert_eq!(actual.len(), expected.len());
    let mut peak = 0f32;
    let mut count = 0;
    for (gpu, reference) in actual.iter().zip(expected) {
        assert_eq!(gpu.len(), reference.len());
        for (&a, b) in gpu.iter().zip(reference) {
            let error = (a - b).abs();
            assert!(error <= 2e-6 + 2e-6 * b.abs(), "Metal {a}, CPU {b}");
            peak = peak.max(error);
            count += 1;
        }
    }
    println!("{count} NVFP4 dot products, maximum absolute error {peak:e}");
}

// Optional read-only spot check. No local paths, weights or outputs in the fixtures.
#[test]
#[ignore = "set ZUN_NVFP4_FILE to an Inkling Mini safetensors file"]
fn inkling_projection_samples() {
    use std::fs::File;
    use std::io::Read;
    use std::os::unix::fs::{FileExt, MetadataExt};

    let Some(path) = std::env::var_os("ZUN_NVFP4_FILE") else {
        eprintln!("Skipping local samples: ZUN_NVFP4_FILE is unset");
        return;
    };
    assert!(std::fs::symlink_metadata(&path).unwrap().is_file());
    let mut file = File::open(path).unwrap();
    let mut prefix = [0; 8];
    file.read_exact(&mut prefix).unwrap();
    let len = usize::from_le_bytes(prefix);
    assert!((2..=8 << 20).contains(&len));
    let mut header = vec![0; len];
    file.read_exact(&mut header).unwrap();
    let index: serde_json::Value = serde_json::from_slice(&header).unwrap();
    let base = len as u64 + 8;
    let meta = file.metadata().unwrap();
    let identity = json!({"device":meta.dev(),"inode":meta.ino(),"length":meta.len()});
    let payload = meta.len() - base;
    let mut cases = Vec::new();
    let mut expected = Vec::new();
    let mut bytes = 0;
    for (name, spec) in index["__metadata__"].as_object().unwrap() {
        let Some(key) = name.strip_suffix(".weights.spec") else {
            continue;
        };
        if !key.contains(".routed_experts.") {
            continue;
        }
        let spec: serde_json::Value = serde_json::from_str(spec.as_str().unwrap()).unwrap();
        if spec["scale_mode"] != "nvfp4" {
            continue;
        }
        assert_eq!(spec["bits"], 4);
        assert_eq!(spec["group_size"], 16);
        assert_eq!(spec["layout"], "output_input");
        let width = if key.ends_with(".up_projection") {
            2304
        } else {
            assert!(key.ends_with(".down_projection"));
            1152
        };
        let i = cases.len();
        assert!(i < 40);
        let expert = (17 * i) % 128;
        let row = expert * 2304 + (113 * i) % 2302;
        let mut read = |suffix: &str, dtype: &str, shape: Vec<usize>, offset: usize, size: usize| {
            let t = &index[format!("{key}.weights.{suffix}")];
            assert_eq!(t["dtype"], dtype);
            assert_eq!(t["shape"], json!(shape));
            let start = t["data_offsets"][0].as_u64().unwrap();
            let end = t["data_offsets"][1].as_u64().unwrap();
            let span = shape.iter().product::<usize>() * if dtype == "F32" { 4 } else { 1 };
            assert!(end <= payload && end.checked_sub(start) == Some(span as u64));
            assert!(offset + size <= span);
            let mut data = vec![0; size];
            let position = base + start + offset as u64;
            file.read_exact_at(&mut data, position).unwrap();
            bytes += size;
            (data, position)
        };
        let (global, global_offset) = read("global_scale", "F32", vec![128], expert * 4, 4);
        let global = f32::from_le_bytes(global.try_into().unwrap());
        let mut rows =
            |suffix, dtype, stride| read(suffix, dtype, vec![128, 2304, stride], row * stride, 3 * stride);
        let (packed, packed_offset) = rows("weights", "U8", width / 2);
        let (scales, scale_offset) = rows("scales", "F8_E4M3", width / 16);
        let vector: Vec<_> = (0..width)
            .map(|j| ((j * 73 + i) % 257) as f32 / 127.9 - 1.)
            .collect();
        let mut output = vec![0.; 3];
        cpu::nvfp4_gemv(&packed, &scales, global, &vector, &mut output).unwrap();
        assert!(output.iter().any(|v| v.abs() > 1e-5));
        expected.push(output);
        cases.push(json!({"width":width,"vector":vector,"mapped":{
            "file":identity,"rows":3,"packed":packed_offset,"scales":scale_offset,"global":global_offset
        }}));
    }
    assert_eq!(cases.len(), 40);
    println!("{} projections, {bytes} payload bytes", cases.len());
    compare(cases, expected);
}
