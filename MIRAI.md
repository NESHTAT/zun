# Qwen4 Mirai-M in ZUN

Qwen4 is included in the same **ZUN.app** as GGUF. The Swift chat, menu bar and browser share its existing `Runtime`. The Mac app starts a bundled Rust/Metal helper when the first question is sent. No external Python environment or second app is required for this path.

## Try it

1. Use an Apple Silicon Mac with macOS 27 or later, Metal and at least 32 GiB of unified memory. Allow 22 GiB available for launch. Budget extra memory for long prompts. The app checks available memory, pressure and thermal conditions again at launch.
2. Choose **Find a verified model** and search for **Qwen4**. Download **Qwen4 35B A3B · Mirai M**. Allow 34 GB of free disk space for the [standard checkpoint](https://huggingface.co/trymirai/Qwen4-35B-A3B-M/tree/4d3b9b022df37ee41034b8bf0f52a42b442197ec) (31.54 GB). ZUN verifies six SHA-256 digests, including the DFlash draft, before making the folder visible. If interrupted, reopen the same library and choose **Resume**. The archive contains no weights.
3. Choose **Balanced** in the performance menu. Send a question. Profile changes take effect at the next model start. Choose **Stop** to release memory and clear the session cache.

Existing compatible `Qwen4-35B-A3B-M`, `Qwen4-35B-A3B-Mirai-M` and `Qwen4-35B-A3B-Uncensored-Mirai-M` directories need their tokenizer, encoding, full weights and `speculator` folder. Local files are checked for layout and configuration at launch; the app does not rehash 31 GB on every question.

The 131,072-token context is shared by the prompt, chat history and output. Prefix reuse is in memory and requires a compatible continuation. A new process starts with an empty cache. DFlash uses an adaptive draft budget on eligible greedy requests. Metal kernels select the MXU path where supported; performance varies by hardware and workload. Balanced paces input and generation using measured GPU temperature and its trend. It is not a temperature or power guarantee.

## Reading reply statistics

The chart under a reply shows reused input tokens when the worker reports them. DFlash checks count speculative verification passes (`usage.spec_verify_ct`), not accepted draft tokens or a measured speedup. The GPU peak is the highest valid `Tg0a` sample during the reply. The session peak also includes loading and idle samples through the latest reply. Neither value is inferred from CPU temperature. A rate marked ≈ is estimated from completion tokens and elapsed time after the first visible text.

## Packaging

Build the arm64 worker separately from the compatible Uzu 0.7.14 fork. The build input directory contains `zun-qwen4` and `Notices/{Dependencies.txt,LICENSE.txt,COPYRIGHT-library.html,licenses/}`. The executable must support `--desktop-session`, `--zun-session-key`, `--prefix-cache` and `--q4-lab balanced`. The app passes a per-launch UUID through stdin; the server checks the bearer header on loopback and exits on EOF. Only the key changes on restart; the model ID is the folder name.

```sh
export ZUN_QWEN4_WORKER=/path/to/verified/worker-directory
sh scripts/package-mirai.sh
sh scripts/check-mirai.sh Qwen4-35B-A3B-M
```

The last command uses installed weights, starts a local server, sends two short test questions and checks prefix reuse and shutdown. It does not download anything. The ordinary build without the worker retains the GGUF path.

The release script pins the signed helper by SHA-256 and checks both the app and unpacked ZIP. To reuse the same helper, unpack the verified alpha.13 release and copy `Contents/Helpers/zun-qwen4` and `Contents/Resources/Notices/Qwen4` to `zun-qwen4` and `Notices` under the input directory. The standard CI build tests the fallback without that helper.

For an explicitly requested longer inference check, `ZUN_TEST_MIRAI_METRICS=1` adds a third prompt and prints available metrics without the response text. Missing metrics are shown as `n/a`.

To exercise the installer, set `ZUN_MODELS` to a disposable empty library containing both complete `.zun-<sha256>.partial` weight files from the pinned revision. Run `ZUN_TEST_MIRAI_INSTALL=1 sh scripts/check-mirai.sh`. This consumes the staged files, fetches metadata and the tokenizer, verifies the installation, checks draft preservation and sends the two questions.
