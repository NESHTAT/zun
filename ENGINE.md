# ZUN · Engine notes

[Overview](README.md) · [Contributing](CONTRIBUTING.md) · [License](LICENSE)

The CLI inspects local files, estimates memory and includes an experimental
Inkling chat worker. CPU reference computations remain in opt-in tests.

## Try it

With stable Rust installed, run from the repository root:

```sh
cargo test --workspace --locked
cargo run --locked -- paths
cargo run --locked -- ls
cargo run --locked -- inspect "Model Folder"
cargo run --locked -- plan "Model Folder" --available-bytes 21474836480
cargo run --locked -- schedule "Model Folder"
cargo run --locked -- tokenize "Model Folder" "Привет, мир!"
```

Replace `Model Folder` with a directory name under `~/Models`. Set `ZUN_MODELS`
to an absolute path to use a different model root. Tests use synthetic data.

- `ls` checks for `config.json`, `tokenizer.json` and a single
  `model.safetensors` file.
- `inspect` checks the tensor index and byte ranges, not the weight contents.
  Add `--with-plan` for a single-pass check with an optional memory estimate
  (`null` for layouts without a planner).
- `tokenize` reads the Inkling Mini ByteLevel BPE vocabulary and merge ranks.
  The split expression is fixed in Rust and checked against the bundle.
  Whole vocabulary pieces take precedence over ranked pair merges. Input
  is ordinary text: no chat template, control tokens or implicit BOS.
- `plan` estimates Inkling at 4K or Qwen4 35B-A3B at `--context N`
  (1 through 131072, default 4096). Available bytes are optional and
  supplied by the caller, not measured by the tool.
- `schedule` supports both layouts without executing the model. For
  Inkling Mini it validates the fixed loop and prints 48 visits for a
  context of 1–4096 positions (default 4096). `kv_start` is in
  rows per K or V arena; `history_start` is in FP32 elements. These live
  ranges exclude the extra uncommitted block budgeted by `plan`.

## Qwen4 hybrid memory plan

The planner recognizes the single-file Mirai-M text layout by configuration
and selected tensor names, shapes and dtypes rather than the folder name.
Each group of four layers has three DeltaNet blocks followed by one sparse
attention block. All 40 have 256 routed experts (8 active) and one shared
expert. The planner checks router and expert projections as well as key
mixer tensors; it does not validate every operator or read tensor payloads.

For one text sequence, 30 DeltaNet blocks retain FP32 recurrent matrices
(`32 × 128 × 128` each) and three previous convolution rows (`3 × 8192`
each). The ten attention blocks retain FP16 K and V for two groups of
width 256. The index budget allows one uncompressed 128-element FP32 key
per token per attention layer. The 2,048-token selection budget does not
cap historical storage. Thus fixed state is 65,863,680 bytes and each
position adds 25,600 bytes. `history_bytes` includes the index and both
DeltaNet terms. `estimate.qwen4` breaks these down without double counting.

The plan adds the entire checkpoint and a 3 GiB reserve. No vision input,
speculative branches or extra sequences are modeled. The context limit is
a planning range, not a supported generation length. The Metal working-set
limit and memory pressure are independent constraints.

`schedule <folder> --context N` lays out one contiguous logical arena in
layer order. The 30 DeltaNet visits each have two spans and the ten sparse
visits each have three. Offsets and lengths are bytes, with exclusive end
`offset + bytes`. All 90 spans are 512-byte aligned. `state_bytes` equals
`estimate.kv_bytes + estimate.history_bytes`; both commands use the same
schedule. No arena is allocated. To check a local header and exercise
rejection of modified in-memory metadata, set `ZUN_QWEN4_DIR` to the model
folder and run `cargo test -p zun-model hybrid_layout -- --ignored`.

### Indexed MLX bundles

Indexed MLX bundles use a separate `Sharded` reader. It matches every
tensor to exactly one shard and validates the offset ranges per file.
`metadata.total_size` may count either payload alone or all bytes including
headers. `read_range` reads only within one tensor via its original file
descriptor. The planner assumes full residency; PLE offload is excluded.
The experimental MLX worker uses a standalone isolated Python interpreter
and `generate_step` with a 64-token prefill chunk. It never uses the
high-level generation wrapper that adjusts wired-memory limits. No model
scripts are imported. The process receives one JSON request at a time
through a private pipe, with no listening socket.

The reviewed Qwen3.8 text template is identified by its SHA-256 and
architecture. Its text-only path uses a tokenizer without added tokens
for message bodies and supplies role and thinking delimiters separately.
The same ByteLevel vocabulary decodes the response, buffering incomplete
UTF-8 across token boundaries. The reviewed path calls `load_model`
directly so that a second tokenizer and a Python token table are not
needed. Both configured EOS IDs stop the stream. Unexpected control
or padding IDs fail the request. It does not evaluate Jinja.
`mlx_worker.py <absolute-model-dir> --check`
with the isolated runtime (`-I -S -B`) validates this path before importing
MLX. For other templates `runtime` denotes metadata checks only. Run
`python3 -I -S -B apps/zun-mac/tests/mlx_worker_test.py` to test the
protocol. With `ZUN_QWEN38_DIR` and the matching Python 3.11 runtime,
the same test also checks the local tokenizer without loading weights.

ZUN can run `--check` with a valid plan even if the full weight budget
does not fit. The memory pressure and swap checks still apply. Launch
requires the full budget and a fresh plan after cooldown.
The check owns a separate child process with a 20-second deadline. It
accepts only a successful exit and a report with `checked: true`,
`inference: false` and a recognized template status. A check does not
clear the draft or start an inference session.

### Qwen4 MLX N-gram row reader

`qwen4::ple::Table` validates 128 partitions with affine INT4 codes,
signed BF16 scales and BF16 biases in groups of 32. For one global
N-gram row ID, a cold lookup requests 64 + 8 + 8 bytes via positional
reads and reconstructs 128 FP32 values. These are logical bytes; actual
storage traffic depends on page size, readahead and the OS cache. A
four-way cache holds 4,096 decoded rows per table and replaces a slot
only after a complete, finite decode. `Table::step` reads the checkpoint's
three multipliers and 16 disjoint head ranges via the validated lookup,
combines the current ID with up to two previous IDs and gathers eight
bigram and eight trigram rows. Only the sequence owns the two-token history;
the EOS from `text_config` resets it after a successful gather. The table
stays read-only. `local_ple_rows` checks boundary rows against an independent
reference with `ZUN_QWEN4_DIR` pointing at the MLX oQ4e bundle.

`ple::Block` is the CPU reference for the second layer's residual input.
It holds the two affine 8-bit projections in packed form, uses groupwise
RMS normalization and computes a signed square-root gate for each stream.
The four convolution taps read positions t−9, t−6, t−3 and t. The per-sequence
FP32 ring costs 288 KiB. Token history and the ring advance together only
after all 8,192 resulting channels pass finiteness checks. This block uses
the MLX checkpoint layout, separate from the rotated linear weights.

`ple::AttentionEntry` extends that transaction through the attention
hyper-connection. Its 8192 → 256 → 8192 affine path produces channel
gates for the 2048-channel mixer input. A separate 8192 → 4 projection
returns raw logits for `Streams::inject`, which applies the sigmoid once.
The PLE history commits only when both branches succeed. The local
`local_ple_attention_entry` test corrupts the final bias in memory and
retries the same synthetic input with the original coefficient.

`ple::Layer` extends this CPU reference through DeltaNet, a second
hyper-connection, the BF16 router, eight affine INT4 experts and one
shared affine INT8 expert. `open_at` selects one of the 30 DeltaNet or
10 sparse attention layers by zero-based index. Only index 1 owns PLE.
Sparse query and gate halves are interleaved per head on disk; the CPU
reference consumes all queries first and all gates last. The KV append
is rolled back if an expert read or residual write fails. For the oQ4e
layout, eight sets of gate/up/down slices request 13.5 MiB of logical
payload out of a 432 MiB routed bank; this is not physical I/O or RSS.
`delta::State::preview` computes the candidate matrix directly from the
old state without cloning it. In single-layer `step` the residual,
convolution window and recurrent state commit after the last projection.

On the seven-shard 35B-A3B oQ4e checkpoint, isolated CPU tests with
synthetic residuals retried a failed expert read at indices 1 and 39.
The output L1 sums were 3259.1128211824034 and 6544.120281955271,
respectively. At index 39 two identical inputs produced 16 selections
and 8 distinct expert loads. Both 8,192-channel results matched the
single-position result exactly. This repeated-input case exercises
reuse, not typical routing overlap or end-to-end throughput. To reproduce
with `ZUN_QWEN4_DIR` pointing to the MLX checkpoint:

```sh
cargo +stable test --locked -j 1 -p zun-core -- --ignored --nocapture --test-threads=1 local_ple_delta_moe local_sparse_moe
```

`ple::TextGraph` connects the 40 CPU layer references in order. It reads
one affine INT8 embedding, replicates it across four streams, and keeps
the PLE layer and sequence state between steps. Other layers are reopened
once per chunk of up to 16 prompt positions. Each layer visits positions
in chronological order before the next layer opens. The chunk uses up to
512 KiB for four-stream rows. A single 576 KiB buffer receives the packed
codes, scales and biases of each routed projection in turn. Cancellation
is checked between positions and before each selected expert. A cold
prompt of N tokens requires 1 + 39 × ceil(N / 16) layer loads.

Within a chunk the mixer advances in token order, then MoE groups the
selected positions by expert ID. Each distinct expert loads the packed
up, gate and down projections once per layer chunk. Results scatter into
the original per-token rank slots before reduction (up to 1 MiB of FP32
rows for 16 positions). A failed chunk invalidates all sequence states.
`Completion` reports selections and distinct loads separately. Each
avoided load saves 1,769,472 logical bytes for this checkpoint; the OS
cache determines physical traffic. Single-token decode has no such reuse.
The final hyper-connection feeds an affine INT6 vocabulary projection.
Four codes occupy three bytes. Greedy selection scans 256 rows at a time
(416 KiB of packed weights and parameters); prefill can skip the scan.
Interruption inside a step discards the sequence to avoid mixed positions.
This is a numerical reference, not a measured generation backend.

`generation::Request` binds the codec, checkpoint and token budget for
one raw continuation or text-only chat. The last prompt step predicts the first output.
The decoder buffers split UTF-8 bytes, stops on ID 248044 or 248046 and
rejects unhandled controls or padding. The CPU loop requires a caller
guard and an external watchdog. The CLI exposes only preparation through
`complete --check` and does not invoke this loop.

`Qwen4Codec::chat_prompt` builds a separate effort system message,
optional system instructions, visible history pairs and a final user
turn. Each data segment is encoded without interpreting special markers.
Historical assistant turns have empty reasoning blocks. With `off` the
generation prefix closes the reasoning block immediately. Otherwise the
CPU loop counts reasoning tokens until ID 248069 without emitting their
bytes. The same token limit covers reasoning, controls and visible output.
The CLI checks one user turn; history and system input are library-only.

`Qwen4Codec` reads ordinary ByteLevel BPE text using the fixed Qwen4
split rule. It shares the ranked merge queue with Inkling but accepts
the Qwen4 string-pair merge format and a distinct 248,044-entry byte
vocabulary. Decoder slices must be concatenated before UTF-8 conversion.
Control IDs and unused LM-head padding are not ordinary text. No custom
tokenizer code is executed. Run `cargo test -p zun-model local_qwen4_text
-- --ignored` with `ZUN_QWEN4_DIR` set to the MLX oQ4e folder.

`residency` reports two planning scenarios for the requested maximum
context and the occupied prefix. The optional text-only scenario subtracts
only the validated packed N-gram payload and the `vision_tower.` tensors,
then adds the row cache. It retains all other weights, metadata, history
and reserve. It does not account for OS file cache or actual backend
temporaries. The token reader is not wired into end-to-end generation;
ZUN still gates launches using the full-residency plan.

### OptiQ input rows

`qwen38::Embedding` uses three positional reads per token on the validated
shard descriptors. Each of 248,320 rows stores 5,120 unsigned codes, 80 BF16
scales and 80 BF16 biases. The group size and bit width are per-tensor
overrides: the 4-bit checkpoint has 8-bit embeddings. The reference returns
the original packed bytes or expands one row to FP32. With `ZUN_QWEN38_DIR`
set to the local OptiQ folder, run `cargo +stable test --locked -j 1 -p zun-core
qwen38:: -- --include-ignored --test-threads=1` to check four rows.

The `residency` scenario replaces 1,350,860,800 input bytes with 25,920
bytes for one packed and one decoded row. It retains all output weights,
KV, recurrent history and the reserve. It excludes OS file cache and
backend-specific transient allocations. `Head::scores` streams the untied
output projection in blocks of 64 rows, accumulating in f64 and reporting
FP32 logits to a cancellable visitor. The separate `vocabulary_offload`
estimate counts both buffers (374,336 bytes). It requires 1,350,860,800
logical output weight bytes per full prediction, regardless of OS caching.
The local test compares six scores to an independent reference, interrupts
after the second block and checks bounds. The MLX worker does not use these
readers; neither scenario is a launch budget.

### Qwen4 affine Metal projections

`QWEN4_AFFINE` accepts MLX row-major INT4 and INT6 with 64-column
groups, and INT8 with 64- or 128-column groups. The shader decodes
four codes per lane and shares that vector across up to four positions.
The Swift encoder accepts 1–16 positions. `Qwen4DeltaProjection` writes
QKV, Z, B and A into consecutive slices of the 12,352-float input for
`Qwen4Delta`, then projects its readout without a host synchronization.
This is an experimental encoder outside the ZUN path. The opt-in
`qwen4_affine` test compares against an independent bitwise CPU reference
and checks guard regions around output slices.

### Qwen4 CPU KV pages

The sparse CPU state allocates one 64 KiB FP32 page per 16 positions
per attention layer. Each position stores 512 keys followed by 512
values. Attention reads selected rows directly; growth moves page
pointers only. A failed layer step drops a newly added page and rolls
back the index. Uncommitted slots in an existing page are overwritten
on retry. `complete --check` reports a payload ceiling for ten layers,
excluding the separate index, recurrent state and allocator overhead.
The final generated token is never fed back. This CPU figure is distinct
from the FP16 residency estimate.

The CPU-only `KvFormat::Q8` option stores signed symmetric codes with
one FP32 scale per 64 consecutive channels. It quantizes keys after
normalization and rotation, and raw values separately. A page is 17,408
bytes including scales. The FP32 block index and FP64 pending sum are
unchanged. Attention decodes each selected pair into a single 4 KiB
scratch row shared across all 16 query heads, retaining chronological
online softmax order within each head. FP32 remains the default.
`Request::with_kv` fixes the format before allocating sequence state.
The synthetic 17-position comparison tests numerical error and rollback,
not answer quality or long-context recall.

For long prefixes, the index scores complete blocks in order and keeps
at most 1,024 `(f32, u32)` candidates, trimming to the best 512 before
continuing. Lower block IDs break ties. The final IDs are sorted by
position before adding the partial tail. At 128K, the candidate payload
is 8 KiB instead of 384 KiB for all scores and 64-bit IDs. These figures
exclude the returned positions, historical index keys and KV pages.

### Qwen4 single-token Metal experts

`Layer::pack_routed` validates eight distinct IDs and their gains before
reading into a caller-owned 13.5 MiB buffer. Each rank stores up, gate,
then down, each with packed codes, BF16 scales and BF16 biases. The
separate `pack_shared` buffer holds 3,244,032 bytes of INT8 weights.
Discard incomplete buffers on cancellation or I/O errors. Keep submitted
buffers immutable until the GPU completes.

`Qwen4Experts` encodes fused up/gate/SiLU, down and rank-ordered mixing
in three dispatches, with 90 KiB of private intermediate storage. The
shared sigmoid gain is applied separately from the eight normalized
router gains. This encoder is experimental and has no ZUN binding.

### Qwen4 input vocabulary

`Qwen4Input::open` validates the hybrid input specification, tensor
shapes, permutation and H128 output signs. It retains the same open
file descriptor used for the index, a 248,320-entry map and 2,048 signs
(1,001,472 bytes of resident table data). `row(token)` uses the mapped
position, not the token ID, to choose the first 12,416 symmetric INT8
rows or the remaining 235,904 affine INT4 rows. The logical reads after
initialization total 2,112 or 1,104 bytes per row including scales and
zero points. These are byte counts, not measured disk traffic.

`qwen4::embedding::decode` expands groups of 64 with BF16 scales, then
applies inverse H128 and the output signs. A synthetic impulse checks
both encodings against a closed-form result. With `ZUN_QWEN4_DIR` set,
`cargo test -p zun-model local_input_boundaries -- --ignored --nocapture`
reads the first and last packed rows of each part without running a layer.
The catalog and planner still read only configuration and header data.

### Qwen4 DeltaNet CPU reference

`qwen4::delta::State::step` takes a projected row of 12,352 floats:
Q and K (2,048 each), V and gate (4,096 each), then 32 update and 32
time logits. Only Q/K/V pass through the causal four-tap filter and SiLU.
Two value heads share each L2-normalized Q/K pair. Queries also scale by
`1/sqrt(128)`. Each head updates its own value-by-key matrix with
`S' = d S + sigmoid(beta) (v - d S k) kᵀ`, where
`d = exp(-exp(log_rate) softplus(time + bias))`. The output is scaled
RMS normalization of `S' q` multiplied by the sigmoid gate.

The reference accumulates in FP64 and stores FP32 history and recurrent
state. It stages the next state separately to reject invalid steps without
advancing history. Temporary reference allocations are not part of the
persistent state plan. Neither projection nor a full decoder is run here.

### Qwen4 DeltaNet Metal experiment

The standalone Metal path uses three serial dispatches per projected
token. The first updates 8,192 independent filter channels. The second
assigns one SIMD group to each of 4,096 value channels, with four keys
per lane. It updates FP32 state in place. The last applies per-head RMS
normalization and the output gate. Each layer owns its history and matrix.
The experimental adapter also allocates 48 KiB for features and readout.
Discard its state if submission fails. This path is not linked into Inkling
generation and does not enable Qwen4 chat.

`cargo test -p zun-core qwen4` exercises the CPU recurrence, grouped
heads, delayed convolution, reset and error handling. On a cool Apple
Silicon Mac, `cargo test -p zun-metal --test qwen4_delta -- --ignored
--nocapture` runs a synthetic comparison without model files. It checks
five projected inputs, all output channels and the final recurrent
matrix and convolution history. Default swap policy is zero. The test
accepts `ZUN_TEST_STABLE_SWAP=1` for an explicitly selected single run
under the same 512 MiB ceiling and no-growth policy as the CLI.

One synthetic M5 Max run compared 20,480 output values across five steps
(maximum absolute error 4.172325e-7), 524,288 final matrix entries
(8.940697e-8) and 24,576 final history entries (exact). Peak sampled
temperature was 55.45 °C, fans 0 rpm and swap stable at 589,824 bytes.
The test excludes weight projections and model loading. It measures
numerical agreement, not sustained thermals or decoder throughput.

### Qwen4 sparse attention CPU reference

`qwen4::sparse::Index` holds a running sum of raw 128-channel keys and
one FP32 key per completed block. Every fourth push takes the mean, applies
RMS normalization with a unit scale offset, and rotates the first 64
channels at the block's first position. Text queries use the latest
position on all rotary axes. This CPU representation is separate from the
conservative uncompressed memory plan above.

`block_scores` sums four rectified dot products per prepared block key,
using FP64 accumulation without quantization. `positions` ranks complete
four-token blocks by score, breaking ties by lower block ID. The best 512 blocks are expanded
in chronological order. The current incomplete block remains visible,
so ranking starts at 2,052 positions and up to 2,051 rows can contribute.
`attend` consumes transformed Q/K and FP32 values, sharing each KV group
among eight query heads. It computes a stable online softmax with scale
1/16 over the selected rows only. The caller supplies a causal prefix.
`qwen4::layer::SparseLayer::step` reads the four streams and projects
9,856 channels in order: Q (4,096), K (512), V (512), index queries
(512), index key (128) and gate (4,096). It normalizes Q and K per head,
rotates their first 64 channels at the current text position, appends the
current KV row and applies the index and attention. A sigmoid gate precedes
the output projection. Both layer types share the same residual and MoE
completion code. The reference keeps FP32 KV, unlike the FP16 planning
scenario. On failure it truncates appended rows and restores the partial
index sum without copying the entire history.

### Qwen4 expert routing CPU reference

`qwen4::moe::route` applies signed H32 input transforms and BF16 projections
for the 256 routed logits and the independent shared gate. It selects eight
experts, breaking ties by lower ID, and normalizes their weights with a
peak-shifted softmax. `Routing::mix` consumes eight 2,048-channel output
rows in that order and adds the shared output scaled by its sigmoid gate.
`Routing::evaluate` requests only the eight selected experts by ID and
evaluates the shared expert separately. Each projection uses signed H32,
affine INT4 groups of 64 with BF16 scales and packed zero points, then
inverse H32. The 1,024 up channels split into 512 values and 512 SiLU
gates. The down projection returns 2,048 channels. The caller supplies
borrowed slices for individual experts; no full bank is unpacked.

### Qwen4 gated residual CPU reference

`qwen4::layer::Reader` collapses four streams to 2,048 channels before
the output vocabulary. It shares the down/activation/up path with the
layer connections but requires no injection matrix. Layout validation
checks 80 connections and the final reader (809 tensor descriptors).
The final nine tensors occupy 4,425,728 bytes in each local Mirai-M
checkpoint. This is a header measurement, not a generation result.

`Qwen4Head::open` reads those nine tensors only after checking both
INT8 specifications, then validates BF16 scales, signs and norm offsets.
`local_residual_head` uses synthetic streams and the original or Uncensored
Mirai-M reader. Both produced L1 norm 3531.2492126678117 across 2,048
channels (independent f64 butterfly reference: 3531.249139381834).
Four individual channels also agreed within 1e-5. This isolated CPU
check does not exercise the transformer stack or select a token.

`qwen4::residual::Streams` expands one embedding into four rows. The
reader's 256 low-rank values pass through SiLU after division by four.
Readout averages the four independently sigmoid-gated channels. Injection
adds the update with gain `2 sigmoid(logit / 4)` per stream, staging the
result so an overflow leaves all streams unchanged.

### Single-token DeltaNet layer

`qwen4::layer::DeltaLayer::step` joins the two gated residual connections,
DeltaNet and MoE. Each connection independently normalizes four rows,
uses signed H32 INT8 projections for its low-rank reader and BF16 weights
for injection logits. The MLP reads the updated streams. Both streams and
recurrent state commit together, after expert evaluation succeeds.

The full-size synthetic test exercises a single nonzero Q/K/V channel,
identity-like INT4 experts and an independent scalar solution for all
8,192 output elements (absolute tolerance `1e-5`). It also rejects a
missing selected expert without advancing either state. The same fixture
checks 8,192 outputs of a separate sparse layer with a single visible KV row.
A four-position test independently exercises rollback at a block boundary.
These CPU references operate on caller-provided slices; they do not load a
checkpoint or execute a decoder stack or token generation.

## Experimental CLI chat

On Apple Silicon with Xcode Command Line Tools, build from source:

```sh
cargo run --locked -- chat "Model Folder" --check "Only one digit: 2+2?"
cargo run --locked -- chat "Model Folder" "Only one digit: 2+2?"
```

Omit the question to read one line from stdin. Rust validates the bundle,
encodes a direct turn and sends the checked absolute tensor ranges, file
identity, visit order and token IDs to a low-priority Swift worker. The
default Cargo build runs the worker via `xcrun swift` using embedded project sources. It checks
tensor shapes, both vocabulary permutations and finite FP32 constants.
The CLI does not build CPU reference outputs or launch a server.

`--check` stops before Metal initialization. It verified 787 tensors
and 48 visits on the local Mini Q4 bundle. The English example used 24
prompt tokens. `memory` reports the swap/pressure check independently;
`checked` is not a readiness or generation guarantee.

The ZUN build packages a signed `zun-metal-worker` alongside its CLI.
For a standalone macOS arm64 debug build with the same helper:

```sh
sh apps/zun-cli/build-worker.sh target/debug
cargo build --locked -p zun-cli --features compiled-worker -j 1
target/debug/zun chat "Model Folder" --check "Only one digit: 2+2?"
```

Keep the two executables together. The feature selects a fixed sibling
of the running CLI, without consulting the model directory or falling
back to an interpreter. Rebuild both after changes to the protocol.
Both modes use the same Swift source. Metal kernels are still compiled
at inference time.

`--check` reports `worker_ms` from process launch through the first
validated JSON exchange, excluding Rust tokenization and any second turn.
On M5 Max, one debug check per mode on the same English prompt took
7,898.66 ms interpreted and 452.02 ms compiled. Cache state and background
load were not controlled. These are preparation samples without GPU work;
the compiled helper still needs an end-to-end inference run.

With `--system-stdin` after swap options and before `--max-tokens`, the CLI
reads one instruction line before the first question. The codec encodes it
as ordinary text in a system message before the effort setting. It counts
toward the 64-token input budget and is never repeated in follow-ups.

Experimental `--thinking` comes after `--stream` and before `--stable-swap`.
It is incompatible with `--interactive`. The one-shot prompt uses minimal
effort (0.1) and prefills the assistant thinking header. The codec requires
END → ASSISTANT → TEXT between channels, a nonempty answer and sampling EOS.
UTF-8 fragments cannot cross a channel boundary. Stream packets carry
`reasoning_delta` or `delta`; the final CLI report includes both
`reasoning_content` and `answer`. ZUN excludes reasoning from exports.
Its 64-token budget includes both channels and control tokens. This path
has been checked with the real tokenizer and simulated worker output only.

With `--stable-swap` the worker accepts at most 512 MiB of existing swap,
requires five identical cool readings and stops on any observed increase
over the preceding sample. ZUN's opt-in resets on quit. A `--check`
only samples memory once. By default generation requires zero swap, normal memory pressure, room for
the checkpoint plus 3 GiB in the recommended working set and supported
AppleSMC sensors. Before generation the worker waits up to 60 seconds for
five consecutive readings below 55 °C, one second apart. A reading at
55–79.99 °C resets the streak. A reading at or above 80 °C or a failed
memory or sensor check stops the worker immediately. During generation
the worker checks the hottest sensor at submission boundaries. Below 60 °C
the next check is due after 25 ms. At 60–64.99 °C it sleeps 4 ms and
rechecks, with a 20 ms interval after a warm reading. At 65–69.99 °C
the sleep is 10 ms and the interval is 10 ms. An in-flight command can
delay the next reading; this is not a hardware temperature limiter.

At 70 °C or a jump of at least 5 °C to 65 °C or higher, new submissions
pause until two consecutive readings below 64 °C, 25 ms apart. Every
reading includes the memory checks. Ten cumulative seconds in these
holds end the turn with `thermalTimeout`. A reading of 80 °C or higher
or unavailable telemetry always stops the request, including during
a hold. The worker changes neither fan settings nor system power limits.
`cargo test -p zun-metal --test guard -- --ignored` exercises these paths
with synthetic temperatures and time, without running a model.

The per-turn `thermal` report includes `peak_c` (hottest sampled sensor
during active generation), `pauses` (sleep calls), `holds` (extended
cooling events), and `pause_ms` (observed time in all sleeps). These
pauses are already inside engine timings, separate from startup cooldown.

Single-turn mode allows 64 input tokens including
headers and defaults to 12 generated tokens including EOS. Append
`--max-tokens N` after all other flags to set a limit of 3–64 in either mode.
Truncation is an error.

On success, `timing_ms` separates the guard wait (`cooldown`), Metal
library creation (`library`), time from starting the engine to the first
sample (`engine_first_token`) and time from the first to the last sample
(`remaining_tokens`). The latter includes message and sampling markers.
For the first turn `request` runs from tokenizer setup through answer
decoding, including Swift worker startup but excluding catalog inspection
and user input. Subsequent timing starts after the next line is read.
By default only complete answers are emitted. With `--stream` after
`--interactive` (or on its own), the worker reports each sampled token
immediately. Rust buffers incomplete UTF-8 bytes and flushes one JSON line
per nonempty text delta, excluding control tokens. Each turn ends with the
normal `answer` object, which already contains the full text. Replace the
preview with it rather than appending it. A guard failure, invalid token,
missing EOS or truncated stream cannot commit an answer. `--check` and
`--stream` are mutually exclusive.

On M5 Max, a single debug CLI run of `Only one digit: 2+2?` with Inkling
Mini ZUN Q4 returned `4` (24 prompt tokens, 3 sampled including controls).
The request took 56.34 s including 36.57 s waiting for cool samples,
7.40 ms creating the library, 10.78 s to the first engine token and 0.67 s
for the remaining controls. This was an isolated run with a pre-existing
1.1875 MiB swap baseline and an external stop on any increase. Swap did
not grow. The normal build requires zero swap. This one-digit answer is
not a throughput benchmark.

`chat <folder> --interactive` accepts at most four turns and defaults to
eight sampled tokens per turn (ZUN selects 32). Each input has a
64-token budget, including 15 control and system tokens for the first
message and five control tokens for each follow-up. `--check` reports planned KV
positions: `prompt + limit - 1` for one turn, plus `3 × (64 + limit)` for interactive
mode. A four-line `--check` with 64 input tokens on each line and a limit
of 64 verified the maximum of 511 positions without GPU inference. This
corresponds to 191.625 MiB of FP32 K/V payload across 48 visits. The
four-turn stream has been exercised with synthetic worker replies; the
measured model dialogue below covers two turns.
After printing the first answer, the CLI sends only the encoded suffix.
The worker commits the previous EOS once, preserves all visit state and
checks for cooldown before continuing. A blank line, `/exit`, EOF or
60 seconds idle ends the session. The worker monitors resources while idle.
Follow-ups may reuse four seconds of continuous idle samples below 55 °C
with unchanged swap. A gap over 500 ms invalidates the window. A fresh
reading is mandatory before resuming; an insufficient window falls back
to the full five-sample preflight. Hard limits remain active throughout.

Use `--check --interactive` to verify the exchange without GPU
inference. The example above followed by `Add 1 to that. Only one digit.`
checked 24 and 15 tokens respectively. The same prompts then completed
in one debug CLI session on M5 Max, using the interpreted Swift worker:

| Turn | Answer | New prompt IDs | Sampled IDs | Request | Cooldown | Engine to first sample | Remaining samples |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Initial | `4` | 24 | 3 | 47.329 s | 28.518 s | 9.650 s | 0.596 s |
| Follow-up | `5` | 15 | 3 | 35.216 s | 27.530 s | 6.862 s | 0.817 s |

The session lasted 82.95 s, including 56.05 s of cooldown. The external
monitor reported a 71.5 °C peak and 0 rpm. The isolated test allowed the
same pre-existing 1.1875 MiB of swap and stopped on any increase; swap
stayed constant. The last two samples in each turn are control tokens.
The different input lengths preclude attributing the timing gap to caching alone.

## ZUN for macOS

[ZUN 0.1.0-alpha.15](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.15)
includes Smart Select, chat, the catalog, memory planner and [local GGUF and Qwen4 Mirai-M API](GUIDE.md#terminal-and-other-apps). The ZIP is ad-hoc signed, not
notarized by Apple. Compare `shasum -a 256 ZUN-0.1.0-alpha.15-macos-arm64.zip`
against its entry in `SHA256SUMS.txt`. The CLI is inside `ZUN.app/Contents/Helpers/zun`.
No weights are bundled. Release builds include a pinned llama.cpp archive for GGUF. ZUN verifies the archive, server and libraries before use.

On Apple Silicon with macOS 14 or newer, stable Rust and Xcode Command Line
Tools, build and open the locally signed app:

```sh
sh apps/zun-mac/build.sh
open "target/ZUN.app"
```

Use `ZUN_PACKAGE=1 sh apps/zun-mac/build.sh` for distribution builds
with remapped Rust paths and bundled dependency notices (requires Python 3
and the stable Rust documentation component).

The fox menu provides model selection, system graphs and server statistics.
Use Models to select a parent directory for this session. The bundled CLI
inspects the index; the memory slider changes only the estimate.

**Chat in browser** starts an opt-in Network.framework listener on a
dynamic IPv4 loopback port. ZUN opens the system browser with a random
session capability in the fragment. The page immediately removes it from
the current URL. The listener serves four fixed assets, checks the host,
and requires both the exact origin and the capability for POST requests.
The browser watches the active conversation over a bounded, coalescing
NDJSON stream. It shares the native controller, generation guard and stop
action. Archived conversations are not sent. Disabling access closes the
listener and all streams, and invalidates the capability.

The last-turn panel uses a monotonic clock from ZUN submission to the
first published answer frame containing a non-whitespace character. This
includes preparation, cooldown and any preceding reasoning time. Reasoning
alone never triggers the metric. The browser reports that same ZUN
measurement; it does not include transport to the browser or screen paint.

Source builds open a standalone chat window. With the server stopped,
select Inkling Mini ZUN Q4 in the composer. The shield button validates the first question
and reports the memory gate. **Send** starts the bundled CLI and compiled
worker in interactive streaming mode. ZUN passes questions over stdin
and reads deltas followed by a validated answer. The menu can stop this session; closing the
window also ends it. The external server cannot be started from ZUN
while the bundled session is active.

The chat's local-server selector uses a separately installed ZUN 0.1.
`start --dry-run` reports the server's own 4K memory plan. ZUN checks
the requested model, profile and loopback endpoint before launch. The
server session owns one memory gate. A four-second cold window sampled at
200 ms or faster gates launch and ZUN requests, with another sample at
submission. A watchdog samples during loading, generation and idle time.
The server has its own additional checks. Other local clients contacting
the server directly do not pass through ZUN's request preflight.

Weight downloads stream into hidden `.zun-<sha256>.partial` files on the
model volume. A retry resolves a fresh URL at the pinned revision and
requires HTTP 206 with an exact `Content-Range` for nonempty prefixes.
An ignored range never appends a second copy. ZUN checks the entire
file against the LFS SHA-256, including the saved prefix. A mismatched
digest resets that file. Verified earlier shards move back from staging
on a subsequent transfer failure. Cancellation discards partials.
Run `sh scripts/check-studio.sh` on Apple Silicon to test the transfer
delegate offline with a mock URL protocol, malformed ranges, a corrupt
prefix, a cached file, and a symlink. The script accepts `ZUN_BUILD_GUARD`.
It compiles the model and chat controllers without the window, settings
and menu sources. Run `sh apps/zun-mac/build.sh` to check the full UI.
Both scripts keep separate Swift objects in `target/.studio-*.o` so an
interrupted link or packaging step need not recompile Swift. Reuse requires
matching source paths and contents, build scripts, toolchain, SDK, target,
deployment setting and object digest. The offline tests still run on cache hits.
For short compilation windows, set `ZUN_SWIFT_PARTS=1` on either command.
Swift compiles one primary file per invocation, serially. A subsequent run
can reuse completed objects from the same module snapshot after interruption.
This trades additional parsing work for a shorter restart interval.

For the official `Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf` text checkpoint,
ZUN recognizes `muse-glimmer`, 52 blocks and embedding length 6656
in the leading scalar metadata (up to 16 KiB, 128 fields, before arrays).
This probe selects a preset, not a file integrity check. Other layouts
keep generic GGUF settings. Set `ZUN_MUSE_GGUF_ROOT` to a models directory
containing the official checkpoint to exercise catalog detection and
preflight without inference in `sh scripts/check-studio.sh`.

ZUN requests temperature 1, top-p 0.95 and top-k 64. The effort control
starts at `low` rather than the template's `xhigh` because the default
reply budget is small. Companion DFlash and mmproj files are not chat
models. The separate Rust Safetensors planner recognizes `muse_glimmer`
with 13 global layers and 39 local layers. Its FP16 KV payload for N
positions is `1024 * (13*N + 39*min(N,2048))` bytes. This does not change
the GGUF launch budget or enable Muse in the Python MLX adapter.

The separate `zun_core::muse::Embedding` reader targets the official
`Muse-Glimmer-1.5-30B-INT4` Safetensors checkpoint. Each token reads 3328
packed bytes and two sets of 26 FP16 values (3432 bytes total). Even
channels use the low nibble. Reconstruct `(code + offset) * scale` in
FP32, then round to BF16, ties to even. This is a distilled checkpoint:
the original BF16 model is not a bitwise reference for this operation.
To check the decoder, set `ZUN_MUSE_SAMPLE` to a directory containing
one raw row each of `weight_packed`, `weight_scale`, `weight_offset`
and an independently reconstructed little-endian `decoded.bf16`, then
run `cargo +stable test --locked -j 1 -p zun-core muse::tests::local_embedding_row -- --ignored`.
This test bypasses the file index and does not run inference.

The GGUF CPU reference `backend::cpu::q4k_gemv` consumes type 12 rows
directly. A 144-byte block expands to 256 FP32 values at a time; the dot
product uses FP64 accumulation. This is separate from the fractional Q4
reader. For an offline cross-check set `ZUN_Q4K_SAMPLE` to a binary stream
of little-endian records: `u32 width`, `width/256 * 144` packed bytes,
then `width` FP32 values from an independent decoder, e.g. ggml's
`dequantize_row_q4_K`. Run `cargo +stable test --locked -j 1 -p zun-core
local_q4k_rows -- --ignored --nocapture`. Keep these weight samples outside
the repository. This compares decoded values and a deterministic projection,
not the performance of a complete model.

`zun_model::GgufQ4K` indexes single-file GGUF v3 with FP32 and Q4_K
tensors of rank 1–2. It streams past tokenizer metadata, caps the header
at 64 MiB, checks aligned tensor spans and reads exact rows from the
original descriptor. This narrow reader does not limit the separate
llama.cpp adapter. `GgufQ4K::open_muse` additionally checks the 1.5 30B
text preset, including the 52-entry sliding/full attention schedule, token
table length, and the names, ranks, dimensions and storage types of all 731
tensors. This checks layout, not the contents of weights or tokenizer strings.
The ignored `local_gguf_ranges` test uses this stricter path and expects
`ZUN_MUSE_GGUF` and `ZUN_Q4K_SAMPLE` containing these rows in order:
`token_embd` 0 and 200000, `output` 202047, `blk.0.attn_q` 123,
`blk.3.attn_output` 0, `blk.25.ffn_gate` 19967, `blk.51.ffn_down`
6655 and `blk.51.attn_k` 255 (all `.weight`).

Experimental `zun_q4k` assigns one SIMD group to one output row. Eight
lanes read 32 packed bytes for a pair of 32-value groups. Each lane uses
both nibbles of four bytes and reuses the weights for up to four positions.
The host encoder accepts 1–16 positions and a contiguous matrix buffer.
It is not connected to the ZUN runtime. The ignored `q4k` Metal test
requires explicit approval and an independent watchdog. It uses synthetic
rows of widths 256, 4096, 6656 and 19968, checks output guards and compares
175 projections against Rust. Swift type checking alone does not compile
the Metal shader. A guarded Apple Silicon run of this dyadic fixture
matched all 175 Rust outputs exactly and preserved all 32 sentinel values.
This tests indexing and arithmetic, not real-weight error or throughput.

Single-file GGUF chat uses the bundled llama.cpp b13521
installation. Discovery pins the Hub revision, file size and LFS SHA-256.
ZUN installs verified data under `GGUF-<sha256>` without fetching
repository scripts. The GGUF header check is only a format filter; actual
architecture support is determined by the server. The preflight uses file
size plus 5 GiB as a heuristic for a 4K context. Dense Qwen3 headers with
explicit context, layer count, KV head count and key/value dimensions can
enable 8K, 16K and 32K. For `N` tokens the incremental FP16 KV estimate is
`(N - 4096) × layers × KV heads × (key length + value length) × 2` bytes.
This is a planning estimate, not a measured working set. Missing or unsupported
metadata keeps the 4K default. Launch checks the file and budget again after cooldown.
Auto considers each supported window against the same available-memory sample
as admission. Windows above 4K require an additional 1 GiB margin. The optional
llama.cpp `--cache-ram` limit (0, 256, 512 or 1024 MiB) is budgeted in full,
including at 4K. No disk prompt cache is configured. The final window remains
fixed for the life of the child process.
Quiet uses one CPU thread and disables CPU polling for generation and prompt
processing. Balanced and Max use two threads with runtime-default polling.
The microbatch sizes are 32, 64 and 128 respectively. Auto resolves at launch.
The child has one slot, no built-in UI or agent tools,
and an ephemeral API key passed through stdin. ZUN checks health and session-specific model
alias before sending a chat request. GGUF and MLX retain the sensor cooldown
and hard temperature stop. They use macOS memory pressure and estimated
available RAM instead of a swap baseline. Loading requires normal pressure;
after readiness a warning is tolerated. Critical or unknown pressure, less
than 1 GiB available, missing memory data or serious/critical thermal state
stops the session. The external ZUN 0.1 path retains its swap gate.

For a question that starts a server, ZUN timestamps submission, the call
to `Process.run()` and the first confirmed ready state with `ContinuousClock`.
Readiness includes status polling latency. Only the matching pending question
receives these timestamps. Both first-text intervals end at the same first
non-whitespace `LiveReply` answer frame, excluding reasoning frames and
browser delivery. The shorter interval starts at reply reset after readiness.
Neither interval measures server decode throughput.

On M5 Max, a SwiftUI integration harness exercised the ZUN chat controller
and the packaged release helpers with the same two prompts as the CLI.
Inkling returned `4` and `5`. The request times were 20.68 and 14.21 s,
including 4.51 and 4.76 s of cooldown. Time from engine start to the first
sample was 14.03 and 8.42 s. The external monitor recorded 49.61 °C peak,
0 rpm and zero swap. This single run used different thermal conditions from
the debug CLI session; elapsed times are not a controlled speed comparison.

For server-backed chat, select a trusted, separately installed ZUN 0.1 application
under Server. ZUN runs its helpers on manual start only, with the selected
model and profile (Eco by default). This optional runtime serves on
`127.0.0.1:8003`. It is not part of the standalone Rust engine.
Closing the window keeps the menu and any running server available.
Stop or Quit ends the server launched by ZUN. Chat history stays in
memory unless local JSON storage is enabled. Counters can be reset in Status.
Chat settings export the current and archived conversations as
a JSON array of message lists. Imported records are read-only and never
enter the inference context. Returning from settings does not stop chat.

ZUN uses the same display buffer for local JSON lines and the optional
server's SSE content deltas. A display link advances the visible prefix
by whole characters, with larger steps when a backlog builds. Only the
new suffix fades in. The link is invalidated when the suffix settles,
on cancellation or when a new turn starts. Reduce Motion bypasses the
reveal effect. Partial replies stay out of chat history and future prompts.

## Check the compute kernels

`zun-core` implements row-wise RMSNorm with optional per-channel scale and
matrix-vector multiplication (GEMV), both with f64 accumulators. The
experimental FP32 Metal kernels are shared by the opt-in tests and
the source CLI chat worker. On a Mac with Metal and Swift command
line tools, use:

```sh
cargo test --locked -p zun-metal --tests -- --ignored --nocapture --test-threads=1 --skip prefix::
```

The Swift test adapter compiles the embedded shader at runtime. It submits
one command buffer for widths 1, 31, 32, 129 and 2304, with and without
scale. The test compares four synthetic rows per case (zero, near zero,
unit and large magnitudes) against Rust with epsilon `1e-6` and tolerance
`2e-6 + 2e-6 * abs(reference)`. GEMV uses one SIMD group per row and tests
seven shapes including 9 × 2304 and 2304 × 9. Its tolerance is
`1e-5 + 2e-6 * abs(reference)`. No model weights are required.

NVFP4 GEMV reads packed E2M1 pairs (low nibble first), a nonnegative
E4M3FN scale per 16 weights and one FP32 multiplier per expert. The kernel
does not materialize a dense weight matrix. Six synthetic shapes exercise
all 127 supported scale codes and both Inkling expert widths.

Optionally set `ZUN_NVFP4_FILE` to a trusted local Inkling Mini
`model.safetensors` when running the tests above. This reads three rows
from one expert per projection, comparing the Rust and Metal results on
synthetic inputs. Keep the file unchanged for the duration of the test.
The CPU reference reads the samples independently. On Apple Silicon the
Metal adapter maps page-aligned regions of the same file read-only, checks
file identity and buffer addresses, and binds packed weights, group scales
and expert multipliers with `bytesNoCopy`. Synthetic inputs are still copied.
This checks arithmetic agreement, not generation quality or throughput.

`inkling_tokens` uses five fixed vocabulary IDs with `ZUN_INKLING_FILE`.
Rust and Metal independently look up the checkpoint permutation. Metal
maps just the selected rows, decodes INT8 or affine INT4 and performs
the signed inverse H128 in one dispatch per token. Layer 0 consumes the
result directly. The test compares embeddings and the running block
against Rust. It does not tokenize text or predict the next ID.

For the attention input projections, set `ZUN_INKLING_FILE` to the same
trusted checkpoint. `inkling_qkvg` checks the full 8,600 × 2,304 and
6,552 × 2,304 matrices from layers 0 and 5 on synthetic vectors. Rust
evaluates the signed, normalized 32-point Hadamard matrix directly;
Metal uses a SIMD butterfly and passes the transformed vector to INT8
GEMV in a private buffer. The weight bytes are centered at 128 and each
group of 64 columns has a BF16 scale per output row. Layer 5 also uses
two 1,056 × 2,304 projections with an inverse signed Hadamard transform
after GEMV. Each produces 1,024 state values and 32 convolution taps.
`zun_core::inkling::AttentionInput` exposes borrowed slices of the returned
rows for local and full attention, validating all lengths before use.

For each layout `inkling_qkvg` follows five consecutive positions from the
input projection through K/V convolution, per-head Q/K clipping, V RMS
normalization, relative attention with sinks, sigmoid gating and the
2,304 × 3,072 output projection. Metal encodes these passes in one command
buffer. Rust independently computes the reference from the same synthetic
inputs. The test compares intermediate and final values after GPU completion.
The two layers run independently. Metal retains three raw rows each for
K and V, then appends their normalized versions to a separate KV cache.
The CPU oracle uses chronological arrays. The test shortens the local
window to four tokens to force eviction on step five; the full layer keeps
all five. The model's actual local window is 1,024.

The four-tap causal depthwise convolution test uses synthetic seven-token
inputs with zero left padding. With `ZUN_INKLING_FILE` set it also reads
layer 0 key, value, mixer output and MLP output filters and layer 5 key
and value filters. The latter add four synthetic coefficients per output
token and group of 128 channels, ordered oldest to newest.

Single-token grouped-query attention uses 128 channels and a per-head
softmax sink. The CPU reference uses a two-pass f64 sum. The Metal kernel
normalizes online in one SIMD group per head, with an optional sliding
window. Optional relative bias clips each 16-channel head vector to an
L2 limit of 8 and applies profiles by token age, including across cache
wraps. Distances of 1,024 or more contribute no bias. The Metal kernel
folds this term into the dot product without a separate logits buffer.
Tests use synthetic states and optionally layer 0 and 5 profiles from
`ZUN_INKLING_FILE`. Full Inkling attention scales query and relative
scores by `1 + 0.1 × ln(max(1, tokens / 8192))`, leaving sinks and local
layers unchanged. Sparse synthetic histories test the boundary through
16,384 tokens, not model generation at that length.

The Inkling MoE router projects a 2,304-element input onto 128 BF16 rows.
It ranks sigmoid scores plus expert bias, breaking ties by lower ID, then
normalizes the eight selected probabilities without bias using a scale
of 8 and epsilon of 1e-6. With `ZUN_INKLING_FILE`, the `top_eight` test
compares real router weights on synthetic inputs for layers 0 and 5
(direct) and 20 and 23 (signed Hadamard input).

For layers 0, 20 and 23 the same test reads back the eight Metal router IDs,
maps only the selected matrix slices and runs both projections, capped
SiLU gating and weighted reduction in a second command buffer. The CPU
reference selects its own IDs. The test compares each expert's output
and the final 2,304 channels on a synthetic input. Layer 0 uses NVFP4.
Layers 20 and 23 exercise affine INT4 with BF16 scales per 64 columns,
packed zero points per row pair and signed H32 input and output transforms.

`inkling_qkvg` also checks five consecutive positions of layer 0 from
synthetic FP32 residual inputs. Each backend normalizes its input and passes its
own attention result through the mixer output convolution, two-source
AttnRes read, scaled RMSNorm, router, selected experts and MLP output
convolution. The running block receives the MLP update; the original
source is retained separately. Two independent three-row Metal rings
are checked against batch CPU convolutions through wraparound. Metal
passes the attention buffer directly to the residual stage and MoE.
The host reads the selected IDs before binding expert slices. A per-file
cache retains up to 256 MiB of mapped views for repeated projections.
This checks arithmetic agreement, not generation quality.

The Rust schedule visits layers 0–5, three passes of 6–17 and layers
18–23. Each visit has its own KV range and history for four convolutions.
The residual driver retains two messages from the preceding pass and
starts each repeat from the same prefix. Tests use synthetic layer bodies
to check sequencing, message lifetime and the five final residual sources.
`repeated_pass_gates` separately checks rank-64 mixing on real layer 6,
11 and 17 weights with synthetic inputs (`ZUN_INKLING_FILE`).

`inkling_prefix` checks the first six visits on one fixed input token
(`Hello`, ID 32269). Point `ZUN_INKLING_FILE` at `model.safetensors` in
the complete local bundle. The Rust schedule runs real attention and MLP
bodies for layers 0–5. Metal starts from the same ID, retains its own
residual buffers and switches from a shared read to separate Q/K/V reads
at layer 5. By default the host reads eight IDs per layer to bind expert
slices. The test compares routing order, weights and 2,304 residual
channels at each layer.

`inkling_first_pass`, `inkling_repeated_passes` and `inkling_transformer`
extend this check to 18, 42 and 48 visits respectively. On repeated
passes the local attention gates produce three inputs. Rust computes
three full projections and extracts the relevant rows. Metal dispatches
only those rows (6,552 + 1,024 + 1,024), preserving the full scale stride.
The last four layers use INT4 experts and signed router inputs. The full
test compares the normalized 2,304-channel output from five residual
sources. It covers one position, before vocabulary projection and sampling.

```sh
cargo test -p zun-metal --test int8 --config 'profile.test.package.zun-core.opt-level=2' -- inkling_transformer --ignored --nocapture --test-threads=1
```

### One-step prediction

Set `ZUN_INKLING_FILE` to the `model.safetensors` file in a trusted, complete
Inkling Mini bundle. The `prefix::` tests require this fixture. Run just the
next-token test from the repository root:

```sh
cargo test --locked -p zun-metal --test int8 --config 'profile.test.package.zun-core.opt-level=2' -- inkling_next_token --ignored --nocapture --test-threads=1
```

The input is one fixed ID (32269, `Hello`), without a chat template.
After the 48 transformer visits, the untied output head projects 9,984 INT8
rows with H128 and 190,074 INT4 rows with H32. Metal reads the original
190,076-row scale stride; Rust removes the two padding entries per group.
Both restore token order and apply `30 × tanh(x / 30)`. Metal selects the
maximum on the GPU, preferring the lower ID on ties. The test checks all
scores against the CPU reference and decodes the result with the local
ByteLevel vocabulary. The decoder returns bytes so UTF-8 can span tokens.

On M5 Max with Inkling 2 Mini Uncensored ZUN Q4 both paths selected ID 11
(`,`), with a maximum absolute score difference of 5.72 × 10⁻⁶. This is a
single position, not a throughput measurement or a multi-token chat test.

### Cached continuation

With the same bundle, check the transition to the second position:

```sh
cargo test --locked -p zun-metal --test int8 --config 'profile.test.package.zun-core.opt-level=2' -- inkling_cached_pair --ignored --nocapture --test-threads=1
```

Metal feeds its own greedy ID back into the embedding lookup. Each of the
48 visits retains a separate KV cache and four convolution rings across
positions. Residual blocks and loop messages restart for each token. The
CPU reference recomputes attention and convolutions from chronological
projection histories, independently of Metal's cache.

On M5 Max the two paths selected IDs 11 and 68014 (comma and two newlines)
after `Hello`. All 768 expert selections agreed. The maximum absolute
score errors were 5.72 × 10⁻⁶ and 6.68 × 10⁻⁶ respectively.

`inkling_continuation` runs up to eight greedy steps, stopping on a control
token. Only the first two positions return full diagnostic data for CPU
comparison. This is raw text completion with fixed input, not chat.

`inkling_prompt` tokenizes `Столица Франции —` into five IDs. During
prefill the next input comes from the prompt, not the predicted ID.
Intermediate positions skip the vocabulary projection except for the first
position used for CPU comparison. Starting at the last input, Metal chooses
four greedy tokens. On the local Inkling Mini ZUN Q4 fixture the resulting
text was `Столица Франции — Париж — является`. This test checks the input
round trip and generation path, not CPU parity on the four generated tokens.

### Session resources

For repeated layers the Metal adapter maps the read-only checkpoint once
and binds page-aligned slices on demand. Each buffer keeps its mapping
alive through completion. If reserving the virtual range fails, the
adapter falls back to individual mappings. The 256 MiB view cache gives
priority to projections shared across visits. A separate cache reuses
compute pipelines by kernel name within one Metal library and serial
session. KV and convolution histories remain private to each visit.

Before GPU indexing, `inkling_cached_pair` on M5 Max with Inkling Mini ZUN Q4 used one mapping
(14,966,226,944 virtual bytes). The sum of new Metal weight buffer lengths
fell from 6,932,152,320 to 5,764,399,104 bytes (−16.85%). The cache retained
268,140,544 bytes. The first position created 20 compute pipelines; all
1,171 lookups on the second were hits. These counters do not measure
physical memory, throughput or energy.

### Prefill command boundaries

In the sliced path, the last expert pass of an intermediate input position
and the first router of the next position share a command buffer. The
input ID is already known. The worker checks the guard before the next
position and again before committing. No command remains pending at a
sample or a turn boundary. For 24 prompt IDs the expected number of host
waits through the first sample is `23 × 48 + 49 = 1153` instead of 1176.
Decode still requires 49 waits per sampled position. `host_waits` counts
actual synchronous completions over the entire turn, not milliseconds.
The scheduling calculation is not a measured latency improvement.

### Paired prefill (opt-in)

`--paired` follows `--system-stdin` and precedes `--lora`. The production
worker groups up to two known IDs, including the carried EOS on follow-ups.
Each visit processes both positions in causal order before waiting for
the router once. Each position owns its own residual blocks, messages,
normalized expert input and router outputs. KV and convolution rings
advance once per position. Each expert mixture is consumed before its
scratch is reused. Only the last input position produces logits; generated
IDs still run one at a time. This groups submissions, not matrix products.
The first prompt's `--check` report includes `prefill_batches`.

Two separate M5 Max runs used `Only one digit: 2+2?` with Inkling Mini
ZUN Q4, 24 input IDs and 3 output IDs including end markers. Both returned
`4`. Serial results are from the preceding revision.

| Metric | Serial | Paired |
|---|---:|---:|
| Host waits | 1,251 | 675 |
| Scratch allocations | 41 | 82 |
| Retained scratch bytes | 381,632 | 763,264 |
| Engine first token, s | 8.643 | 8.621 |
| Cooldown, s | 13.024 | 4.369 |
| CLI request, s | 23.423 | 14.413 |

Paired waits were `12 × 48 + 1 + 2 × 49 = 675`. Peak temperature was
65.11 °C and fans reached 2,511 rpm. Swap stayed at 114.375 MiB with
one-run permission. Cooldown accounts for 8.65 s of the 9.01 s difference.
One sample per mode does not establish a speed or energy advantage.
Odd input lengths were checked for scheduling only.

### Shared INT8 projections (CLI experiment)

`--paired-int8` replaces `--paired` and uses the same two-position schedule.
Each SIMD group loads one row of codes and BF16 scales and accumulates two
independent dot products. The host dispatches exact multiples of four rows.
Split local Q/K/V ranges retain the full scale stride (8,600). Both inputs
are projected before advancing the attention rings in order. The two
attention outputs share a projection before the ordered mixer updates.
Odd tails and decode use single-vector kernels. ZUN uses separate
matrix products even when paired input is enabled.

One M5 Max run of the shared kernel on the same Inkling ZUN Q4 prompt
returned `4` with 675 waits, 82 scratch allocations and 763,264 retained
bytes. `paired_int8_dispatches` counted 1,824 launches across 12 pairs
(`12 × (48 × 2 + 8 × 2 + 20 × 2)`, including full and split local K/V).
Engine first token was 10.336 s versus 8.621 s in the previous paired run.
CLI time was 16.860 s including 4.366 s cooldown. Peak sampled temperature
was 53.91 °C, fans 2,513 rpm, swap stable at 114.375 MiB under a one-run
allowance. This is a short answer check, not numerical equivalence or a
controlled throughput comparison. The CLI switch was separated after this run.

### Metal stage profiling

`--profile` follows the optional pairing flag and precedes `--lora`.
It serializes attention/router and expert commands separately, including
the last expert pass before a new batch or vocabulary projection. Normal
execution keeps its joined command buffers. `prefill` includes sampling
the first token; `decode` processes subsequent generated inputs. Counters
reset per turn. The first attention command includes embedding, and
expert commands include the MLP residual update. Weight unpacking is
fused into the kernels. The profiler does not time it separately.

`host_encode_ms` measures wall time from command creation to the end of
encoding, excluding the pre-commit guard in the current profiler.
`submit_wait_ms` spans commit and synchronous completion;
it includes the GPU interval, not just synchronization overhead. `gpu_ms`
sums Metal end minus start timestamps, and is omitted for a stage with
missing timestamps (`missing_gpu_times`). `bound_bytes` sums the lengths
of newly created weight buffers, including repeated or overlapping ranges.
It is neither physical memory nor traffic. Setup outside commands is excluded.

One profiled M5 Max run, Inkling Mini ZUN Q4, `--paired --profile`,
24 prompt IDs, answer `4` and two control IDs. Totals across both phases:

| Stage | Commands | Host encode, ms | Submit through wait, ms | GPU, ms | New weight buffers |
|---|---:|---:|---:|---:|---:|
| Attention + router | 672 | 619.39 | 3512.46 | 2806.86 | 12709 |
| NVFP4 experts | 616 | 554.70 | 4942.74 | 613.04 | 38896 |
| INT4 experts | 56 | 81.00 | 862.89 | 72.03 | 6864 |
| Vocabulary | 3 | 1.98 | 143.75 | 9.77 | 24 |

All 1,347 commands had GPU timestamps (`14 × 96 + 3` waits). CLI time
was 20.789 s including 8.438 s cooldown; engine first token 10.636 s,
peak 56.64 °C, fans 2,510 rpm, zero swap. The 4.330 s NVFP4 difference
between submit/wait and GPU intervals motivates measuring resource binding
and scheduling separately. It does not identify a cause or estimate the
cost of those stages under the ordinary 675-wait paired schedule.

### Deferred expert completion (CLI experiment)

`--profile-overlap` replaces `--profile`. It commits expert work and
encodes its next consumer on the CPU before checking the expert command.
Only one command may be outstanding. The worker checks completion and
errors before submitting the consumer. It skips `waitUntilCompleted`
only when status is already completed. Intermediate input batches drain
their last expert immediately. Neither mode changes the default scheduler.

`host_waits` counts actual wait calls; adding `skipped_waits` across
stages gives the command count. `commit_ms` and `wait_call_ms` measure
host calls. In overlap mode `submit_collect_ms` includes preparation of
the next command, so it must not be added to host encoding time.
`submit_to_gpu_ms` starts just before commit and may include part of
commit itself. `gpu_encode_overlap_ms` intersects Metal execution with
the following host encoding interval, not CPU utilization. Both cross-clock
metrics are omitted for a stage if timestamps are missing or outside the
host submission/collection interval. `cargo test -p zun-metal --test profile
-- --ignored` exercises these cases using a synthetic clock without GPU work.

The first paired Inkling ZUN Q4 trial was interrupted at the 80 °C guard
(sample 81.52 °C after 10.38 s, stable swap 0.5625 MiB). No completed
answer or timing report was obtained. No speed or thermal benefit is established.

### Sharing expert bindings within a pair

The first position records exact `(file offset, byte count)` views for
the current visit's selected experts. The second looks them up independent
of router rank. The table borrows at most 66 views and 40 MiB of spans
already retained by the command. Extra slices stream normally. References
are cleared after both mixtures are encoded, before the next visit. No
prefetch or cross-token retention is needed during single-position decode.

`pair_hits` includes shared scale/sign tables as well as expert slices;
`pair_bytes` counts their page-rounded spans, not physical memory saved.
`make_buffer_ms` times only the no-copy Metal buffer creation calls inside
`host_encode_ms`. It excludes subsequent submission and GPU execution.

One repeat of the profiled request above returned `4` with 1,347 waits:

| Metric | Previous | With sharing |
|---|---:|---:|
| NVFP4 buffers during prefill | 35,904 | 26,136 |
| INT4 buffers during prefill | 6,336 | 4,968 |
| All new weight buffers | 58,493 | 47,357 |
| Submit through wait, s | 9.462 | 8.150 |
| GPU interval, s | 3.502 | 3.604 |
| Engine first token, s | 10.636 | 9.364 |

9,768 NVFP4 hits and 1,368 INT4 hits accounted for the entire reduction.
All decode counters for pair hits were zero. New weight buffers took
418.75 ms to create across all stages, including 255.09 ms for NVFP4.
The NVFP4 submit/wait interval was 3,997.27 ms including 641.28 ms of
GPU time. Buffer creation happens before submission and cannot explain
that gap directly. CLI time was 15.116 s including 4.357 s cooldown.
Peak 60.80 °C, fans 0 rpm, swap stable at 0.5625 MiB with one-run
permission. These are separate runs with different thermal conditions,
not a controlled speedup or power measurement.

### Session buffers for the serial Metal path

The production worker uses a bounded `VisitScratch` pool for transient
attention projections, gate rows, residual reads, head preparation and
input normalization. It groups buffers by exact length and storage mode.
Each checkout within a visit gets a distinct buffer. Only after the
router's synchronous completion can the next visit reuse those slots.
The normalized expert input lives outside this pool because it crosses
the router wait. Residual blocks, KV and convolution rings, routing
outputs and CPU-visible results have separate lifetimes. The diagnostic
and indexed paths keep independent allocations.

`visit_scratch.hits` and `allocations` count reuses and creations for
this turn only. `retained_bytes` is the sum of logical buffer lengths
retained for the session, capped at 1 MiB. It is not process footprint.
`cargo test -p zun-metal --test visit_scratch -- --ignored --nocapture`
checks buffer isolation, storage modes, recycling and the cap without
submitting GPU work.

One packaged CLI run on M5 Max (36 GiB) with Inkling Mini ZUN Q4 returned
`4` for `Only one digit: 2+2?` (24 input IDs, 3 sampled IDs including
two control markers). Across 26 positions the pool served 29,094 requests
with 41 allocations, 29,053 hits and 381,632 retained bytes. The worker
reported 1,251 host waits. CLI time was 23.423 s including 13.024 s of
cooldown; the first engine token took 8.643 s. Peak temperature was
74.375 °C, fans 2,508 rpm, swap unchanged at 114.375 MiB under a one-run
allowance. This confirms reuse and the short answer, not a speedup or
sustained decode rate.

The worker uploads immutable residual queries and normalization scales
once per physical layer. Test fixtures can vary by visit and retain
separate vectors. Router IDs and weights stay private to each visit; the
next write to each router buffer follows its last consumer on the same queue.
The sliced expert path shares four base scratch buffers: the mixture
is consumed before the next router wait. Indexed dispatch and standalone
expert calls still allocate independent outputs.

On M5 Max a host-only Metal allocation probe compared all 156 vector
references across 48 visits (1,437,696 bytes) against the loaded FP32
arrays. All matched, using 76 distinct vector buffers. For 23 prefill
positions and one prediction, these three buffer families account for:

| Buffer creation calls | Per-position allocation | Session reuse |
|---|---:|---:|
| Residual queries and scales | 3,721 | 76 |
| Router IDs and weights | 2,304 | 96 |
| Expert scratch | 4,608 | 4 |
| Total | 10,633 | 176 |

One allocation-only replay took 89.61 ms then 1.82 ms with reuse.
These counts exclude model bindings, KV and all other temporaries.
No GPU commands were submitted. This does not measure token latency,
peak memory, energy or numerical equivalence of generated replies.

### Optional rank-two attention adapter

`--lora 1…100` follows `--system-stdin` and precedes `--max-tokens`.
Only `Inkling-2-Mini-M` accepts it. The CLI reads a sibling
`Inkling-2-Mini-Uncensored-LoRA` folder, checks the PEFT base, rank and
alpha, then validates the Safetensors index and all 40 FP32 matrices.
Pairs are packed by physical layer, independent of file order. The worker
uploads 860,160 bytes once. For each visit to layers 4–23, one threadgroup
adds `strength × B(Ax)` after inverse rotation of the attention output
and before the causal output convolution. The rank and alpha are both two.
The kernel adds no CPU wait. Base weights are read-only.

One isolated M5 Max test at 75% used synthetic input and the local adapter.
The CPU reference read the original matrices independently and accumulated
in FP64. Maximum absolute error over 46,080 adapted outputs was 7.62e-8;
layers 0–3 stayed unchanged. The GPU interval for 20 dispatches was
0.449 ms. Peak temperature was 72.78 °C, fans 2,509 rpm, swap unchanged
at 114.375 MiB under a single-run allowance. This is not a full-model
quality or throughput measurement.

### Grouped INT4 dispatches

Layers 20–23 each run two affine INT4 projections on eight selected
experts. The up projection uses the same 2,304 floats and polarity vector
for every rank. Apply the signed H32 transform once. For the down
projection, retain eight independent 1,152-float inputs. Both projections
keep the original packed weights and dispatch one GEMV per selected ID;
inverse transforms use that physical ID's signs and write to the router
rank's output slice. No full expert bank is bound.

Each projection now uses three compute encoders (forward transform,
GEMVs, inverse transforms). Across both projections the encoder count
drops from 48 to 6 and the dispatch count from 48 to 41, excluding
activation and mixing. Two private buffers (36 and 72 KiB) cover all
INT4 visits in a full session, replacing 32 transient buffers per visit.
They are separate from the four base buffers counted above.

`cargo test -p zun-metal --test affine -- --ignored --nocapture` runs a
synthetic comparison against independent Metal dispatches on Apple
Silicon. It checks the full expert rows and weighted mixture bitwise,
with shuffled nonconsecutive IDs. No checkpoint is required.

One paired run on M5 Max (36 GiB) used the same synthetic packed data,
pipelines and queue, submitting the independent path first. The GPU
command intervals were 1.299 ms and 1.12825 ms respectively (−13.1%).
All 18,432 expert values and 2,304 mixture values matched bit for bit.
The monitor observed a peak of 70.08 °C and 2,509 rpm. A one-run stable
swap allowance was used; 122.375 MiB remained unchanged. The checked-in
test defaults to zero swap. This single comparison does not establish a
steady-state speedup, energy savings or end-to-end generation speed.

### Shared weight pages

`ZUN_WEIGHT_WINDOWS=1` reserves 8 MiB **within** the 256 MiB view cache
for small slices contained in one native page. Two different offsets on
the same page can then use one Metal buffer. The remaining 248 MiB are
available to exact-range views. A crossing range uses the ordinary path.
The last partial page is checked against the actual file length, including
on hits. This option is independent of GPU expert indexing.

The following opt-in test uses an 8 MiB synthetic file plus an eight-byte
tail, without a model. It checks offset handling, cache saturation, reads
across a page boundary and rejection of invalid ranges.

```sh
cargo test --locked -p zun-metal --test windows -- --ignored --nocapture
```

On M5 Max the two passes read different offsets in each of 512 pages.
With these slices excluded from the exact-range cache, the baseline
created 1,024 buffers (16 MiB cumulative). Shared pages created 512
buffers (8 MiB cumulative), retaining 8 MiB for 512 hits. This synthetic
access pattern does not measure Inkling inference speed or energy.

### GPU-indexed experts

Set `ZUN_INDEXED_EXPERTS=1` for the opt-in `inkling_cached_pair` test.
In this mode the prefix adapter encodes the router, expert projections and weighted
reduction in the same command buffer as attention. One grid dimension
selects the rank, the other selects a row. Up projections share the same
input, while down projections use rank-local activations. INT4 input
signs are shared; output signs and quantization parameters use the
physical expert ID. The separate sliced tests still exercise host binding.

The indexed path binds all 128 experts of a projection but dispatches only
eight. Repeated visits share these views within one position. They are
transient and separate from the 256 MiB retained cache. The test requires
the checkpoint to fit Metal's recommended working set. Larger binding
ranges can increase residency costs; buffer lengths do not measure bytes
read by GPU kernels. Diagnostic ID reads occur after command completion.

On M5 Max the indexed pair matched all 768 CPU expert choices and both
greedy IDs. Host waits fell from 49 to 1 per position. Weight buffer
creations fell from 4,733 to 1,533, but cumulative bound lengths rose
from 5.37 to 27.59 GiB for two positions. Keep sliced binding as the
default pending matched throughput, residency and energy measurements.

### Direct chat

`tokenize <folder> --chat <text>` constructs a text-only turn without
executing template code from the bundle. After the system effort setting
and user message, ZUN supplies the assistant and text control IDs. Zero
effort alone did not reliably prevent a thinking block. Literal control
strings in user text are encoded as ordinary bytes.

With `ZUN_INKLING_FILE` set, run the opt-in check:

```sh
cargo test --locked -p zun-metal --test int8 --config 'profile.test.package.zun-core.opt-level=2' -- inkling_chat --ignored --nocapture --test-threads=1
```

For `Only one digit: 2+2?`, the 24-token prompt produced `4`, end of
message (200010) and end of sampling (200006). The test requires the
answer and EOS within eight generated tokens. CPU comparisons cover the
first input position only. The rest of the turn runs on Metal.

### Follow-up question

```sh
cargo test --locked -p zun-metal --test int8 --config 'profile.test.package.zun-core.opt-level=2' -- inkling_follow_up --ignored --nocapture --test-threads=1
```

In one Metal session `Only one digit: 2+2?` produced `4`, then
`Add 1 to that. Only one digit.` produced `5`. Each answer included end
of message and end of sampling. The first sampled EOS had not entered
the cache yet, so the second turn consumed it once before the 15 new
prompt tokens. The prior answer was not supplied by the test.

The test compares the incremental token sequence with the full prompt
rebuilt in Rust and checks all 48 visit cursors. Each advanced to 44
positions: 24 initial tokens, 3 generated, 15 follow-up tokens, then
2 generated tokens consumed before the final EOS. The cumulative mapped
byte count includes repeated views and is not a memory footprint.

### Engine design choices

The target is one interactive request on Apple Silicon. These are design
references, not runtime dependencies or comparative performance results.

| Decision | Reference | Acceptance check |
| --- | --- | --- |
| Select packed embedding rows before decoding (implemented) | [MLC-LLM fusion passes](https://github.com/mlc-ai/mlc-llm/blob/main/python/mlc_llm/compiler_pass/pipeline.py) | Both formats, remapped IDs, odd row alignment and layer 0 against CPU |
| Bind weights by physical layer, own KV and convolution history by visit | [llama.cpp loop](https://github.com/ggml-org/llama.cpp/blob/master/src/models/inkling2-loop.cpp), [oMLX cache](https://github.com/jundot/omlx/blob/main/omlx/patches/inkling2/cache.py), [mistral.rs](https://github.com/EricLBuehler/mistral.rs/blob/master/mistralrs-core/src/vision_models/inkling2/text.rs) | Compare repeated visits and reset with fresh state, then compare logits |
| Evaluate GPU-indexed expert selection versus mapping eight slices on the host | [MLX gather](https://github.com/ml-explore/mlx/blob/main/mlx/ops.h), [Candle Metal MoE](https://github.com/huggingface/candle/blob/main/candle-core/src/quantized/metal/moe.rs) | Same routes and mixtures; compare host waits, footprint and joules per token |
| Reuse exact prompt prefixes only with matching model and complete state | [vLLM blocks](https://docs.vllm.ai/en/stable/design/prefix_caching/), [SGLang radix tree](https://github.com/sgl-project/sglang/blob/main/python/sglang/srt/mem_cache/radix_cache.py) | Warm and cold logits must agree across window boundaries; measure time to first token |
| Test speculative decoding only after baseline decode works | [Splash target checks](https://github.com/incoai/splash/blob/main/dev/tests/engine/inkling2_target_test.mm), [llama.cpp speculation](https://github.com/ggml-org/llama.cpp/blob/master/docs/speculative.md) | Verify rejection rollback, greedy output, accepted tokens per joule and peak memory |

`zun_core::kv` tracks the live slots of one layer and sequence. A full
cache stops at the context limit; a sliding window reuses the oldest slot.
Both CPU and Metal tests retain FP32 keys and values across successive
steps. Metal appends one row pair per step into persistent private buffers
and reads wrapped rows in chronological order. Tests compare against
fresh CPU attention on the original synthetic sequence. Storage is
`2 × capacity × groups × width × 4` bytes, separate from the quantized
planning scenario in `zun plan`.

## Layout

| Package | Responsibility |
| --- | --- |
| `apps/zun-cli` | Command line, JSON output and integration tests |
| `apps/zun-mac` | AppKit menu, SwiftUI settings, inspection and optional runtime client |
| `apps/zun-web` | Browser view of the current ZUN conversation, bundled without external dependencies |
| `crates/zun-model` | Model discovery, tensor headers and attention layout |
| `crates/zun-core` | Memory estimates and reference CPU operations |
| `crates/zun-metal` | Experimental Metal kernels and numerical checks |
| `crates/zun-system` | Settings and local paths |

Issues and pull requests are welcome. Use small synthetic examples and remove
private paths, credentials and model data from reports.
