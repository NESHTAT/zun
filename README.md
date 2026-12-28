<div align="center">

**English** · [Русский](README.ru.md)

<img src="apps/zun-mac/Icon.svg" width="88" height="88" alt="ZUN">

# ZUN

**Local AI for Apple Silicon**

Ask questions, summarize text and plan your day offline on your Mac.

[Download for Mac](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.15) · [Website](https://zun.neshtat.ru/?lang=en) · [Mac calculator: models, cache and tokens](https://zun.neshtat.ru/?lang=en#memory)

macOS 14+ · Apple Silicon · [Benchmarks](#benchmarks) · [Roadmap](ROADMAP.md) · [Apache 2.0](LICENSE)

</div>

## Get started

1. Unzip the download, move **ZUN.app** to Applications and open it.
2. Choose **Suggest for this Mac** and download the recommended model. Leave the mode on **Auto**.
3. Type “Help me plan my day” and press **Enter**. The first message starts the model on your Mac.

Use the menu bar fox to return to chat. Basic chat needs no Terminal, Python or separate server.

[Guide](GUIDE.md) · [How ZUN works](#how-zun-works) · [Changes](CHANGELOG.md)

| Qwen4 · local chat | Qwen4 · memory before launch |
|:---:|:---:|
| [![Qwen4 explaining context in the Mac app](.github/screens/metal-chat.png)](.github/screens/metal-chat.png) | [![Qwen4 comparing available memory with the launch threshold](.github/screens/qwen4-memory-light.png)](.github/screens/qwen4-memory-light.png) |

<details>
<summary>Swift code example and response statistics</summary>

| Inkling Mini · Swift reply | Response statistics |
|:---:|:---:|
| ![A Swift greeting with a copy button](.github/screens/conversation-dark.png) | <img src=".github/screens/stats-dark.png" width="270" alt="Cache hits, time to first text and generation speed"> |

These Mac app previews use sample data. See [benchmarks](#benchmarks) for measured results.

</details>

<details>
<summary>Coming in Alpha.16</summary>

**Qwen4 Metal · development build.** Select 128K (default) or 256K (beta) before starting the built-in engine. Reply details separate engine time to first token from time to visible text. Estimates carry an ≈ sign.

Development build: turn off **Show ZUN in the Dock** in Chat settings to keep only the menu bar fox. Right-click the fox to reopen Settings.

**Qwen4 engines · in development.** With a compatible local server, choose Auto, ZUN Metal (DFlash) or oMLX (MTP) in chat. Auto reuses a loaded Qwen4. The optional oMLX engine and its weights are separate installations.

**Project notes · in development.** Use the folder button below a reply to save it as Markdown. In a project, use the pencil to create a note or click a document name to edit its local copy.

**Find in chat · in development.** Press **⌘F** in an open conversation to search questions and completed replies. Use **⌘G** and **⇧⌘G** to move between matching messages.

**Reply activity · in development.** Use **⇧⌘I** in a Mac chat to see the current request stage, then select a completed reply to review its sources and measurements.

**Chat branches · in development.** Click the version counter under a reply to preview its continuations and switch to a different path.

**Open a local model · in development.** Drop one GGUF file or a supported model folder into **Models**. Review the format, size and memory estimate, then confirm. ZUN uses the files in place. The sliders on GGUF cards open context and cache settings.

**Monitoring · in development.** Open Monitoring in the sidebar for Mac CPU and GPU load, available memory, thermal state, model status and speed by completed reply.

**Projects · in development.** Press **⇧⌘P** to link the current chat to a project or return to its documents, instructions and archived chats. Use **⇧⌘F** inside a project to find passages and review excerpts before adding them to a draft.

**Editor · in development.** Use **⇧⌘E** to write alongside the chat. The pencil under a reply appends it to your document. Preview Markdown and highlighted Swift, Rust or Python locally. Save a copy with **⌘S**.

**In development · ZUN for Mac.** Click the model name in the message field or press **⇧⌘M**. Search installed models by name and engine, for example `qwen gguf`. The picker shows context and estimated launch RAM when available. Use the sidebar to browse models, get recommendations for this Mac or start a supported model without sending the draft. For image input, use **+** or the **Image** control shown in wide windows with compatible models.

</details>

ZUN now uses macOS thermal status when direct sensor readings are unavailable for Qwen. Memory and overheating checks stay active.

Choose Auto, Quiet, Balanced or Max in chat, the menu bar or a browser tab before starting GGUF or Qwen4. The Qwen4 memory bar compares available memory with the launch threshold, not peak use.

In development, GGUF Auto also checks CPU load and remaining memory at launch. Open chat settings to see why it chose Quiet or Balanced.

In the development build, **How?** below the meter shows up to five other apps by main-process memory use. Select an app to switch to it and save your work. The snapshot stays local. Use **Refresh** to resample or open Activity Monitor for helper processes. The launch meter updates automatically and uses actual available memory, not the sum of these estimates.

In Chat parameters → Profile, choose Auto or 4K–32K for compatible Qwen3 GGUF files. The optional **Auto cache** preserves context and uses up to 1 GiB for prompt reuse only when the estimate leaves at least 1 GiB spare. Extra cache is off by default.

The development build also offers an experimental [Q8_0 KV cache](GUIDE.md#models-and-memory) for compatible Qwen3 GGUF files. It is off by default and does not change launch memory requirements.

Click the chart below a reply for token reuse, time to first text and sampled GPU peak when available. Qwen4 reports DFlash verification passes when used. Approximate generation rates are marked ≈.

Saved chats and JSON exports now preserve answer versions. Browser tabs need history access to switch versions.

When text arrives in a burst, chat catches up immediately and animates the last few words. Browser tabs no longer split the whole answer into words on every frame.

Compare file size, estimated RAM and headroom for a 4K context before downloading a Qwen3 model. Orange shows missing memory. Hover over the download in chat for speed and estimated time remaining.

**[Qwen4 Mirai-M](MIRAI.md)** · Search for **Qwen4** in **Find a verified model** for a 128K chat with the built-in Metal engine. Requires macOS 27+, 32 GiB unified memory, 22 GiB available at launch and 34 GB of free disk space.

To keep conversations after quitting, enable **Settings → Save chats on this Mac**. **⌘K** searches chats. **⌘N** starts a new one.

**Menu bar** · The fox turns orange when the local server is online, even before a model loads. Hover to see the port and status. Open the menu for session counts and the sampled GPU peak when available.

**Browser chat** · Open the fox menu → **Chat in browser** to continue the same conversation. Theme and performance mode are shared. Past chats stay private to the app unless you enable browser history access.

From alpha.14 use **Update and restart** in the fox menu. For older versions, quit ZUN and replace the app in Finder.

[Update ZUN](GUIDE.md#privacy-and-updates) · [Models and memory](GUIDE.md#models-and-memory)

**Other apps** · Start Qwen4 Mirai-M or a GGUF model and open **Settings → Local API → Connect other apps**. Copy the `curl` command or use the session’s URL, model ID and key in an OpenAI-compatible client.

**Alpha:** ad-hoc signed, not notarized by Apple. Macs with 8 GiB may have insufficient memory.

[User guide](GUIDE.md) · [Engine](ENGINE.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)

## How ZUN works

Chat, Quick and the menu bar fox live in one [Mac app](apps/zun-mac).
The [browser tab](apps/zun-web) connects to that session. History access is opt-in.

| Start here | Responsibility |
|---|---|
| [Studio](apps/zun-mac/Studio.swift) → [ChatWindow](apps/zun-mac/ChatWindow.swift) | Launch, menus and chat window |
| [Catalog](apps/zun-mac/Catalog.swift) → [Runtime](apps/zun-mac/Runtime.swift) | Model selection, startup and replies |
| [ChatStorage](apps/zun-mac/ChatStorage.swift) | Import and local chat storage |
| [crates](crates) | Core, model formats, Metal and system resources |
| [scripts](scripts) · [docs](docs) | Builds and checks · website and updates |

## Benchmarks

**Qwen4 35B A3B · ZUN Q4 Uncensored** on a MacBook Pro with M5 Max and 36 GiB of unified memory. These archived measurements use runtime 0.7.14 and a synthetic counting task. They don’t measure the current CLI worker or typical chat speed.

![Median generation speed by input length. DFlash leads Plain at all five lengths.](docs/qwen4-decode.svg)

At **4K input**, DFlash generated tokens **4.21× as fast** as Plain, but the first token arrived **72 ms later**. At 32K, the wait for the first token grew to 11.07 s with DFlash versus 8.92 s with Plain.

| Input | DFlash (tok/s) | Plain (tok/s) | Speedup | TTFT (ms)¹ | Peak (GiB)¹ |
|---:|---:|---:|---:|---:|---:|
| 1K | 359.4 | 71.4 | 5.03× | 220 / 299 | 20.76 / 20.58 |
| 4K | 270.6 | 64.3 | 4.21× | 1356 / 1284 | 21.25 / 20.93 |
| 8K | 270.9 | 65.8 | 4.12× | 2634 / 2472 | 21.44 / 21.00 |
| 16K | 257.5 | 78.2 | 3.29× | 5331 / 4640 | 21.44 / 21.02 |
| 32K | 211.1 | 77.1 | 2.74× | 11070 / 8918 | 21.65 / 21.20 |

¹ DFlash / Plain. **TTFT** is the wait for the first token. **Peak** is the largest observed physical memory footprint of the process. **DFlash** proposes several tokens for the model to verify together; **Plain** generates one at a time.

<details>
<summary>Test setup and Inkling Mini result</summary>

- M5 Max: 18 CPU cores, 32 GPU cores. One request at a time. 1K = 1,024 input tokens.
- Qwen4: repeated padding followed by “count from 1 to 100”, 64 output tokens, temperature 0, reasoning off. Speed and TTFT are medians of five runs per mode and input size, except six for DFlash at 32K. The 32K results combine two warmed processes per mode.
- **Inkling 2 Mini · ZUN Q4 Uncensored**: one Eco run on an experimental engine, 3,870 input and 128 output tokens, no speculative decoding. **42.4 tok/s**, 6.35 s to first token, 14.94 GiB peak. The workload differs from Qwen4, so the results aren’t directly comparable.

</details>

[Interactive charts and CSV](https://zun.neshtat.ru/?lang=en#benchmarks) · [Source data](docs/benchmarks.js)

## Key terms

- **GGUF** — a file format for storing model weights and metadata.
- **Token** — a unit of text the model processes, such as a word or part of a word.
- **Context window** — the maximum number of tokens the model can use at once, including the prompt and reply.
- **Local API** — an interface that lets other apps send requests to a model running on your Mac.
