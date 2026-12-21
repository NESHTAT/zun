use std::fs;
use std::path::Path;
use std::process::Command;

use serde_json::{Value, json};
use tempfile::tempdir;

fn cli(home: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_zun"));
    cmd.env_clear().env("HOME", home);
    cmd
}

fn output(cmd: &mut Command) -> Value {
    let result = cmd.output().unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    serde_json::from_slice(&result.stdout).unwrap()
}

fn weights(dir: &Path, header: &str) {
    let mut bytes = (header.len() as u64).to_le_bytes().to_vec();
    bytes.extend(header.as_bytes());
    bytes.extend([0; 4]);
    fs::write(dir.join("model.safetensors"), bytes).unwrap();
}

fn fixture(home: &Path) -> std::path::PathBuf {
    let dir = home.join("Models/Test Model");
    fs::create_dir_all(&dir).unwrap();
    for file in ["config.json", "encoding.json", "tokenizer.json"] {
        fs::write(dir.join(file), "{}").unwrap();
    }
    weights(&dir, r#"{"x":{"dtype":"F32","shape":[1],"data_offsets":[0,4]}}"#);
    dir
}

#[test]
#[ignore = "set ZUN_QWEN4_DIR; preflight only, no forward pass"]
fn local_completion_check() {
    use std::io::Write;
    use std::process::Stdio;
    let dir = std::path::PathBuf::from(std::env::var_os("ZUN_QWEN4_DIR").unwrap());
    let home = tempdir().unwrap();
    let mut child = cli(home.path())
        .env("ZUN_MODELS", dir.parent().unwrap())
        .arg("complete")
        .arg(dir.file_name().unwrap())
        .args(["--check", "--max-tokens", "1"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all("Привет, мир!".as_bytes())
        .unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success());
    let report: Value = serde_json::from_slice(&result.stdout).unwrap();
    assert_eq!(report["prompt_tokens"], 6);
    assert_eq!(report["cpu_kv"]["max_payload_bytes"], 655360);
    assert_eq!(report["cpu_kv"]["experimental_q8_max_payload_bytes"], 174080);
    assert_eq!(report["inference"], false);
    assert_eq!(report["max_tokens"], 1);
    assert!(report.get("ids").is_none());
    let chat = output(
        cli(home.path())
            .env("ZUN_MODELS", dir.parent().unwrap())
            .arg("tokenize")
            .arg(dir.file_name().unwrap())
            .args(["--chat", "--effort", "high", "Hello"]),
    );
    assert_eq!(chat["count"], 23);
    assert_eq!(chat["ids"][9], 1496);
    assert_eq!(chat["ids"][22], 248068);
    assert_eq!(chat["effort"], "high");
    let pages = output(
        cli(home.path())
            .env("ZUN_MODELS", dir.parent().unwrap())
            .arg("residency")
            .arg(dir.file_name().unwrap())
            .args(["--context", "131072", "--used", "17"]),
    );
    assert_eq!(pages["cpu_kv_pages"]["active"]["fp32_bytes"], 1_310_720);
    assert_eq!(pages["cpu_kv_pages"]["active"]["experimental_q8_bytes"], 348_160);
    assert_eq!(
        pages["cpu_kv_pages"]["maximum"]["experimental_q8_bytes"],
        1_426_063_360
    );
    assert_eq!(pages["cpu_kv_pages"]["maximum"]["saved_bytes"], 3_942_645_760_u64);
    assert_eq!(pages["maximum"]["kv_bytes"], 2_684_354_560_u64);
}

#[test]
fn muse_glimmer_local_cache_stops_growing_at_2048() {
    let home = tempdir().unwrap();
    let p = home.path();
    let dir = fixture(p);
    fs::write(
        dir.join("model.safetensors.index.json"),
        r#"{"weight_map":{"x":"model.safetensors"}}"#,
    )
    .unwrap();
    let pattern = [
        "sliding_attention",
        "sliding_attention",
        "sliding_attention",
        "full_attention",
    ]
    .repeat(13);
    let mut config = json!({"model_type":"muse_glimmer","text_config":{
        "num_hidden_layers":52,"num_key_value_heads":2,"head_dim":128,
        "sliding_window":2048,"max_position_embeddings":1048576,"layer_types":pattern}});
    let file = dir.join("config.json");
    fs::write(&file, config.to_string()).unwrap();
    let report = output(cli(p).args(["residency", "Test Model", "--context", "131072", "--used", "2048"]));
    assert_eq!(report["active"]["kv_bytes"], 104 * 1024 * 1024);
    assert_eq!(report["maximum"]["kv_bytes"], 1742 * 1024 * 1024);
    assert_eq!(
        output(cli(p).args(["plan", "Test Model"]))["estimate"]["kv_bytes"],
        130 * 1024 * 1024
    );
    config["text_config"]["layer_types"][3] = json!("sliding_attention");
    fs::write(file, config.to_string()).unwrap();
    assert!(
        !cli(p)
            .args(["plan", "Test Model"])
            .output()
            .unwrap()
            .status
            .success()
    );
}

#[test]
fn single_file_mlx_is_distinct_from_native_and_never_bypasses_a_broken_index() {
    let home = tempdir().unwrap();
    let p = home.path();
    let dir = fixture(p);
    assert!(output(cli(p).arg("ls"))[0].get("mlx").is_none());
    let config = json!({"model_type":"qwen2","hidden_size":1024,"num_attention_heads":8,
        "num_key_value_heads":2,"num_hidden_layers":12,"max_position_embeddings":4096,
        "quantization":{"bits":4,"group_size":64,"mode":"affine"}});
    fs::write(dir.join("config.json"), config.to_string()).unwrap();
    let catalog = output(cli(p).arg("ls"));
    assert_eq!(catalog[0]["mlx"], true);
    let report = output(cli(p).args(["inspect", "Test Model", "--with-plan"]));
    assert_eq!(report["weights"]["shards"], 1);
    assert_eq!(report["weights"]["tensors"], 1);
    assert_eq!(report["weights"]["payload_bytes"], 4);
    assert_eq!(report["weights"]["bits"], 4);
    assert_eq!(report["estimate"]["kv_bytes"], 4 * 4096 * 12 * 2 * 128);
    assert_eq!(
        report["estimate"],
        output(cli(p).args(["plan", "Test Model"]))["estimate"]
    );
    let model = zun_model::Sharded::open(&p.join("Models"), "Test Model").unwrap();
    let mut row = [1; 4];
    model.read_range("x", 0, &mut row).unwrap();
    assert_eq!(row, [0; 4]);
    assert!(model.read_range("x", 1, &mut row).is_err());
    let extra = dir.join("model-extra.safetensors");
    fs::copy(dir.join("model.safetensors"), &extra).unwrap();
    assert!(
        !cli(p)
            .args(["inspect", "Test Model"])
            .output()
            .unwrap()
            .status
            .success()
    );
    fs::remove_file(extra).unwrap();
    fs::write(dir.join("model.safetensors.index.json"), "{}").unwrap();
    assert!(
        !cli(p)
            .args(["inspect", "Test Model"])
            .output()
            .unwrap()
            .status
            .success()
    );
}

#[test]
fn shard_map_controls_read_boundaries_and_planning() {
    let home = tempdir().unwrap();
    let p = home.path();
    let dir = fixture(p);
    fs::rename(dir.join("model.safetensors"), dir.join("a.safetensors")).unwrap();
    weights(&dir, r#"{"y":{"dtype":"U8","shape":[4],"data_offsets":[0,4]}}"#);
    fs::rename(dir.join("model.safetensors"), dir.join("b.safetensors")).unwrap();
    fs::write(
        dir.join("config.json"),
        json!({"model_type":"llama","hidden_size":1024,
        "num_attention_heads":8,"num_key_value_heads":2,"num_hidden_layers":12,
        "max_position_embeddings":4096})
        .to_string(),
    )
    .unwrap();
    let index = dir.join("model.safetensors.index.json");
    let valid = r#"{"metadata":{"total_size":8},"weight_map":{"x":"a.safetensors","y":"b.safetensors"}}"#;
    fs::write(&index, valid).unwrap();
    let report = output(cli(p).args(["inspect", "Test Model", "--with-plan"]));
    assert_eq!(report["weights"]["shards"], 2);
    assert_eq!(report["estimate"]["kv_bytes"], 4 * 4096 * 12 * 2 * 128);
    let active = output(cli(p).args(["residency", "Test Model", "--context", "4096", "--used", "256"]));
    assert_eq!(active["active"]["kv_bytes"], 4 * 256 * 12 * 2 * 128);
    assert!(active.get("cpu_kv_pages").is_none());
    assert_eq!(active["maximum"], report["estimate"]);
    assert!(
        !cli(p)
            .args(["residency", "Test Model", "--context", "256", "--used", "257"])
            .output()
            .unwrap()
            .status
            .success()
    );
    let model = zun_model::Sharded::open(&p.join("Models"), "Test Model").unwrap();
    let mut data = [1; 2];
    model.read_range("y", 2, &mut data).unwrap();
    assert_eq!(data, [0; 2]);
    for offset in [3, u64::MAX] {
        assert!(model.read_range("y", offset, &mut data).is_err());
    }
    for broken in [
        valid.replace("a.safetensors", "../a.safetensors"),
        valid.replace("b.safetensors", "a.safetensors"),
        valid.replace("\"y\":", "\"x\":\"a.safetensors\",\"y\":"),
        valid.replace("size\":8", "size\":9"),
        valid.replace("\"x\":", "\"z\":"),
    ] {
        fs::write(&index, broken).unwrap();
        assert!(zun_model::Sharded::open(&p.join("Models"), "Test Model").is_err());
    }
}

#[test]
fn path_precedence_and_no_implicit_creation() {
    let home = tempdir().unwrap();
    let p = home.path();
    let paths = output(cli(p).arg("paths"));
    assert_eq!(paths["models"], json!(p.join("Models")));
    assert_eq!(fs::read_dir(p).unwrap().count(), 0);
    let settings = Path::new(paths["settings"].as_str().unwrap());
    fs::create_dir_all(settings.parent().unwrap()).unwrap();
    fs::write(settings, r#"{"models_dir":"/Volumes/External SSD/Models"}"#).unwrap();
    assert_eq!(
        output(cli(p).arg("paths"))["models"],
        "/Volumes/External SSD/Models"
    );
    let custom = p.join("Custom Models");
    let paths = output(cli(p).env("ZUN_MODELS", &custom).arg("paths"));
    assert_eq!(paths["staging"], json!(custom.join(".staging")));
    assert!(
        !cli(p)
            .env("ZUN_MODELS", &custom)
            .arg("ls")
            .output()
            .unwrap()
            .status
            .success()
    );
    assert!(!custom.exists());
}

#[test]
fn adapter_pairs_are_ordered_by_physical_layer_and_checked() {
    let root = tempdir().unwrap();
    let dir = root.path().join("Inkling-2-Mini-Uncensored-LoRA");
    fs::create_dir(&dir).unwrap();
    let config = json!({"peft_type":"LORA","base_model_name_or_path":"thinkingmachines/Inkling-2-Mini",
        "r":2,"lora_alpha":2,"bias":"none","fan_in_fan_out":false,"use_dora":false,"use_rslora":false});
    fs::write(dir.join("adapter_config.json"), config.to_string()).unwrap();
    let mut index = json!({});
    let mut data = Vec::new();
    for i in (4..24).rev() {
        for (part, shape) in [("B", [2304, 2]), ("A", [2, 3072])] {
            let start = data.len();
            let sign = if part == "A" { 1.0 } else { -1.0 };
            data.extend_from_slice(&(sign * i as f32 / 32.0).to_le_bytes());
            data.resize(start + shape[0] * shape[1] * 4, 0);
            index[format!("base_model.model.model.llm.layers.{i}.attn.wo_ud.lora_{part}.weight")] =
                json!({"dtype":"F32","shape":shape,"data_offsets":[start,data.len()]});
        }
    }
    let header = index.to_string();
    let mut file = (header.len() as u64).to_le_bytes().to_vec();
    file.extend_from_slice(header.as_bytes());
    file.extend_from_slice(&data);
    let path = dir.join("adapter_model.safetensors");
    fs::write(&path, &file).unwrap();
    let values = zun_model::inkling_lora(root.path()).unwrap();
    assert_eq!(values.len(), 215040);
    for (i, pair) in values.as_chunks::<10752>().0.iter().enumerate() {
        let expected = (i + 4) as f32 / 32.0;
        assert_eq!([pair[0], pair[6144]], [expected, -expected]);
    }
    let last = file.len() - 4;
    file[last..].copy_from_slice(&f32::NAN.to_le_bytes());
    fs::write(path, file).unwrap();
    assert!(zun_model::inkling_lora(root.path()).is_err());
}

#[test]
fn hides_staging_and_rejects_escape() {
    let home = tempdir().unwrap();
    let p = home.path();
    let dir = fixture(p);
    fs::create_dir(p.join("Models/.staging")).unwrap();
    fs::write(p.join("Models/.staging/config.json"), "{}").unwrap();
    fs::remove_file(dir.join("encoding.json")).unwrap();
    assert!(
        cli(p)
            .args(["inspect", "Test Model"])
            .output()
            .unwrap()
            .status
            .success()
    );
    fs::remove_file(dir.join("tokenizer.json")).unwrap();
    assert_eq!(
        output(cli(p).arg("ls")),
        json!([{"name":"Test Model","missing":["tokenizer.json"]}])
    );
    for name in ["Test Model", "../Models/Test Model", ".staging"] {
        assert!(!cli(p).args(["inspect", name]).output().unwrap().status.success());
    }
}

#[test]
fn rejects_overflow_gaps_overlap_duplicates_and_truncation() {
    let home = tempdir().unwrap();
    let p = home.path();
    let dir = fixture(p);
    assert_eq!(
        output(cli(p).args(["inspect", "Test Model"]))["weights"]["tensors"],
        1
    );
    for header in [
        r#"{"x":{"dtype":"U32","shape":[18446744073709551615],"data_offsets":[0,4]}}"#,
        r#"{"x":{"dtype":"U8","shape":[3],"data_offsets":[1,4]}}"#,
        r#"{"x":{"dtype":"U8","shape":[4],"data_offsets":[0,4]},"y":{"dtype":"U8","shape":[2],"data_offsets":[2,4]}}"#,
        r#"{"x":{"dtype":"U8","shape":[2],"data_offsets":[0,2]},"x":{"dtype":"U8","shape":[2],"data_offsets":[2,4]}}"#,
        r#"{"x":{"dtype":"U8","shape":[5],"data_offsets":[0,5]}}"#,
    ] {
        weights(&dir, header);
        assert!(
            !cli(p)
                .args(["inspect", "Test Model"])
                .output()
                .unwrap()
                .status
                .success()
        );
    }
}

#[test]
fn plan_counts_repeated_layers_and_reports_shortfall() {
    let home = tempdir().unwrap();
    let p = home.path();
    let dir = fixture(p);
    let layers: Vec<_> = (0..24)
        .map(|i| {
            json!({"mixer":{"body_config":{
                "type":"AttentionConfig","is_kv_sharing":false,"head_dim":128,"num_groups":8,
                "sliding_window_size": (i % 6 != 5).then_some(1024)
            }}})
        })
        .collect();
    let order: Vec<_> = (0..24).cycle().take(48).collect();
    let mut config = json!({"decoder_config":{"transformer_config":{
        "model_dim":2304,"layer_order":order,"layer_configs":layers
    }}});
    let file = dir.join("config.json");
    fs::write(&file, config.to_string()).unwrap();
    let result = output(cli(p).args(["plan", "Test Model", "--available-bytes", "1"]));
    let inspected = output(cli(p).args(["inspect", "Test Model", "--with-plan"]));
    assert_eq!(inspected["estimate"], result["estimate"]);
    assert!(result["estimate"].get("qwen4").is_none());
    for context in ["0", "4097", "131072", "131073", "-1"] {
        assert!(
            !cli(p)
                .args(["plan", "Test Model", "--context", context])
                .output()
                .unwrap()
                .status
                .success()
        );
    }
    let size = dir.join("model.safetensors").metadata().unwrap().len();
    assert_eq!(result["estimate"]["total_bytes"], 3_787_358_208_u64 + size);
    assert_eq!(
        result["margin_bytes"],
        1 - result["estimate"]["total_bytes"].as_i64().unwrap()
    );
    config["decoder_config"]["transformer_config"]["layer_order"][0] = json!(24);
    fs::write(file, config.to_string()).unwrap();
    let unsupported = output(cli(p).args(["inspect", "Test Model", "--with-plan"]));
    assert_eq!(unsupported.get("estimate"), Some(&json!(null)));
    assert_eq!(unsupported["weights"]["tensors"], 1);
    assert!(
        !cli(p)
            .args(["plan", "Test Model"])
            .output()
            .unwrap()
            .status
            .success()
    );
}
