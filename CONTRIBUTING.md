# Contributing

**English** · [Русский](CONTRIBUTING.ru.md)

Open a PR for a focused change. Discuss public API, architecture and model format changes in [Issues](https://github.com/NESHTAT/zun/issues) first. Use `feat/`, `fix/` or `docs/` branches.

| Area | Source |
| --- | --- |
| Native chat, downloads and local API | `apps/zun-mac` |
| Browser chat | `apps/zun-web` |
| CLI and JSON output | `apps/zun-cli` |
| Model files and memory planning | `crates/zun-model`, `crates/zun-core` |
| GPU kernels and CPU comparisons | `crates/zun-metal` |
| Preferences and paths | `crates/zun-system` |
| English and Russian website | `docs` |

## Checks

Run the relevant checks from the repository root. Use stable Rust with rustfmt and Clippy, Node.js for web tests, Chrome and Python 3 for the site, and Apple Silicon with Xcode Command Line Tools for the app.

```sh
sh scripts/check-fast.sh
node --test --test-concurrency=1 apps/zun-web/tests/submission.test.cjs
python3 -I scripts/check-site.py
```

Both macOS checks use the same ZUN sources and run temporary test executables. Only the build command creates `target/ZUN.app`.

| Purpose | Command |
| --- | --- |
| Functional checks: model files, history, local API and updates | `sh scripts/check-studio.sh` |
| Interface checks: chat, settings, navigation and draft preservation | `sh scripts/check-workspace.sh` |
| Build ZUN for Mac | `sh apps/zun-mac/build.sh` |

Set `CARGO_NET_OFFLINE=true` with a populated dependency cache. Baseline tests use synthetic data. See [engine notes](ENGINE.md) for opt-in Metal tests. Report maximum error against CPU, chip, RAM, revision, model, quantization and token counts. Separate prefill from generation and document the sampling interval for energy measurements.

Describe the problem, fix and checks. Use synthetic screenshots. Keep credentials, personal paths, conversations and weights out of Git. Preserve [third-party notices](THIRD_PARTY_NOTICES.md). See [security](SECURITY.md) and [publishing](PUBLISHING.md).
