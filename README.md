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

## Layout

| Package | Responsibility |
| --- | --- |
| `apps/zun-cli` | Command line, JSON output and integration tests |
| `crates/zun-model` | Model discovery, tensor headers and attention layout |
| `crates/zun-core` | Memory estimates |
| `crates/zun-system` | Settings and local paths |

Issues and pull requests are welcome. Use small synthetic examples and remove
private paths, credentials and model data from reports.
