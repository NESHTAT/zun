use serde_json::{Value, json};
use std::io::Write;
use std::process::{Command, Stdio};

pub fn run(kernel: &str, source: &str, cases: Vec<Value>) -> Vec<Vec<f32>> {
    let mut child = Command::new("xcrun")
        .args([
            "swift",
            "-e",
            concat!(
                include_str!("../../src/PipelineCache.swift"),
                "\n",
                include_str!("../../src/MappedWeights.swift"),
                "\n",
                include_str!("../../src/InputEmbedding.swift"),
                "\n",
                include_str!("../../src/SelectedExperts.swift"),
                "\n",
                include_str!("../../src/IndexedExperts.swift"),
                "\n",
                include_str!("../../src/MetalKV.swift"),
                "\n",
                include_str!("../../src/Int8Projection.swift"),
                "\n",
                include_str!("../../src/Vocabulary.swift"),
                "\n",
                include_str!("../sequence_attention.swift"),
                "\n",
                include_str!("../first_layer.swift"),
                "\n",
                include_str!("../gate.swift"),
                "\n",
                include_str!("../prefix.swift"),
                "\n",
                include_str!("../metal.swift")
            ),
        ])
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let request = json!({"kernel": kernel, "source": source, "cases": cases});
    let mut input = std::io::BufWriter::new(child.stdin.take().unwrap());
    serde_json::to_writer(&mut input, &request).unwrap();
    input.flush().unwrap();
    drop(input);
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success(), "Metal runner: {}", result.status);
    serde_json::from_slice(&result.stdout).unwrap()
}
