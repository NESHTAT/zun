# ZUN roadmap

**English** · [Русский](ROADMAP.ru.md) · [Downloads](https://github.com/NESHTAT/zun/releases)

One Mac app, one local session. The chat window, Quick, menu bar, browser and API must agree on which model is active. The milestones below are engineering targets, not a list of features in the current download. Each change ships only after its release checks.

## Delivery order

1. **Engine stability.** Compare Metal builds on identical weights and prompts, verify token accounting, all four reasoning levels, 128K and 256K. Gate the unified ZIP on real generation and switching.
2. **Apple Silicon performance.** Measure memory residency, DFlash, heat and long replies before changing defaults.
3. **Standalone installation.** Integrate model management and local services; verify signing and a clean install.
4. **Memory and documents.** Add opt-in recall, local indexing and answers with sources.
5. **Assistant.** Build project actions, automation, scheduling and voice on that foundation.

## Release checks

| Target | User outcome | Acceptance check |
| --- | --- | --- |
| Alpha.16 · unified build | Install one archive, choose a verified model and chat without a terminal. | Validate the actual ZIP on a fresh account, run both engines, cancel, switch models, stop, update and roll back. Verify the public checksum before changing the site. |
| Alpha.17 · memory | See a launch deficit, wait for RAM, keep the desired context, and choose a smaller cache. | Match the Workspace and native counters. Test cancellation, low RAM, swap and thermal protection. Compare experimental Q8_0 KV with FP16 for quality and footprint before relaxing any budgets. |
| Alpha.18 · power | Auto adapts to battery, heat, concurrent apps and long input. | Compare Quiet, Balanced and Max at equal context and quality. Separate launch, prefill, decode, GPU temperature and energy. Verify Metal 4 and M5 acceleration with traces, not chip names. |
| Alpha.19 · chat and insights | Read long replies and code comfortably; inspect real measurements. | Test Markdown, tables, highlighted code, sandboxed previews, source cards, keyboard access, reduced motion and long streams. Keep unavailable metrics distinct from zero. |
| Alpha.20 · Quick | Ask, translate, rewrite and explain from another app. | Share the current draft. Test shortcut conflicts, full screen, multiple displays, cancellation and explicit selection or screenshot import. Never send on opening. |
| Alpha.21 · models | Pick an installed or downloadable model by task, RAM and context. | Pin revisions, check licenses and hashes. Compare original and mixed Q3/Q4 builds on different Macs. Publish results with the exact model and runtime. |
| Alpha.22 · projects | Find answers in a selected folder and verify each citation. | Isolate project instructions, files, tools and chats. Start with text, Markdown, code and PDF, then office formats and OCR. Test revocation, deletion, offline indexing and page references. |
| Alpha.23 · memory | Inspect, edit and forget facts saved with permission. | Off by default. Keep project boundaries, test export and deletion, and never recover a removed fact from a stale index. |
| Alpha.24 · voice | Speak, review a transcript, interrupt playback and resume. | Test local recognition and synthesis, permissions, language changes and microphone release. No passive recording by default. |
| Alpha.25 · developer tools | Connect clients to the same model and inspect queued work. | Test loopback API compatibility, scoped keys, per-client limits, fair admission, cancellation and redacted events. Require explicit access to tools and files. |
| Beta → 1.0 | Install and update a trusted build. | Developer ID, notarization, signed update checks, rollback, stable and preview channels. Test first launch and removal on clean Macs. |

## Research and website

- Evaluate prefix reuse, DFlash/DFlash2, adaptive prefill, continuous batching and optional disk-backed KV separately. Check output quality, isolation between clients and deletion on logout before retaining any state.
- Extend the Mac calculator with chip and RAM comparisons, context, KV precision, prompt cache and model recommendations. Keep calculated figures separate from measured ones. Publish only consented, reproducible measurements.
- Track time to first visible text, sustained output rate, peak memory, swap growth, temperature and energy per 1,000 output tokens. Include the machine, software revision, model hash and workload. Never include chat content in a report by default.
