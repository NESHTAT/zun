use serde_json::{Value, json};
use std::process::{Command, Stdio};

pub fn run(kernel: &str, source: &str, cases: Vec<Value>) -> Vec<Vec<f32>> {
    let mut child = Command::new("xcrun")
        .args(["swift", "tests/metal.swift"])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let request = json!({"kernel": kernel, "source": source, "cases": cases});
    serde_json::to_writer(child.stdin.take().unwrap(), &request).unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success(), "Metal runner: {}", result.status);
    serde_json::from_slice(&result.stdout).unwrap()
}
