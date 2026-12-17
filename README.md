# ZUN

An experimental Rust toolkit for local AI on Apple Silicon. This first public
snapshot inspects model files and estimates memory. It does not generate text,
download weights, or start a server.

## Try it

With stable Rust installed, run from the repository root:

```sh
cargo test --workspace --locked
cargo run --locked -- paths
cargo run --locked -- ls
cargo run --locked -- inspect "Model Folder"
cargo run --locked -- plan "Model Folder" --available-bytes 21474836480
```

Replace `Model Folder` with a directory name under `~/Models`. Set `ZUN_MODELS`
to an absolute path to use a different model root. Tests use synthetic data.

- `ls` checks for `config.json`, `encoding.json`, `tokenizer.json` and a single
  `model.safetensors` file.
- `inspect` checks the tensor index and byte ranges, not the weight contents.
- `plan` currently estimates the Inkling 4K layout only. Available bytes are
  optional and supplied by the caller, not measured by the tool.

## Check the first compute kernel

`zun-core` implements row-wise RMSNorm with optional per-channel scale and
an f64 accumulator. The experimental FP32 Metal kernel runs only in an
opt-in test, not in CLI commands. On a Mac with Metal and Swift command
line tools, use:

```sh
cargo test --locked -p zun-metal --test rms_norm -- --ignored --nocapture
```

The Swift test adapter compiles the embedded shader at runtime. It submits
one command buffer for widths 1, 31, 32, 129 and 2304, with and without
scale. The test compares four synthetic rows per case (zero, near zero,
unit and large magnitudes) against Rust with epsilon `1e-6` and tolerance
`2e-6 + 2e-6 * abs(reference)`. No model weights are required.

## Layout

| Package | Responsibility |
| --- | --- |
| `apps/zun-cli` | Command line, JSON output and integration tests |
| `crates/zun-model` | Model discovery, tensor headers and attention layout |
| `crates/zun-core` | Memory estimates and reference CPU operations |
| `crates/zun-metal` | Experimental Metal kernels and numerical checks |
| `crates/zun-system` | Settings and local paths |

Issues and pull requests are welcome. Use small synthetic examples and remove
private paths, credentials and model data from reports.
