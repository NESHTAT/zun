<div align="center">

**English** · [Русский](README.ru.md)

<img src="apps/zun-mac/Icon.svg" width="88" height="88" alt="ZUN">

# ZUN

**Local AI for Apple Silicon**

Ask questions, summarize text and plan your day offline on your Mac.

[Download for Mac](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.15) · [Website](https://zun.neshtat.ru/?lang=en) · [Mac calculator: models, cache and tokens](https://zun.neshtat.ru/?lang=en#memory)

macOS 14+ · Apple Silicon · [Apache 2.0](LICENSE)

</div>

**Available download: Alpha.15.** The features described below reflect the Alpha.16 source preview.

One Apple Silicon download includes compact Mac and browser chat, the menu bar fox, GGUF and Qwen4 Mirai-M. Models and optional service settings stay on your Mac.

## Get started

1. Unzip the download, move **ZUN.app** to Applications and open it.
2. Choose **Find a verified model** or **Suggest for this Mac**. The library shows installed models. Search shows pinned builds with Hugging Face repository downloads and likes. A dash means no data.
3. Type your question and press **Enter**. Your first message starts the model.

ZUN now uses macOS thermal status when direct sensor readings are unavailable for Qwen. Memory and overheating checks stay active.

Choose Auto, Quiet, Balanced or Max in chat, the menu bar or a browser tab before starting GGUF or Qwen4. The Qwen4 memory bar compares available memory with the launch threshold, not peak use.

In Chat parameters → Profile, choose Auto or 4K–32K for compatible Qwen3 GGUF files. The RAM estimate includes the optional prompt cache (up to 1 GiB).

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

## Key terms

- **GGUF** — a file format for storing model weights and metadata.
- **Token** — a unit of text the model processes, such as a word or part of a word.
- **Context window** — the maximum number of tokens the model can use at once, including the prompt and reply.
- **Local API** — an interface that lets other apps send requests to a model running on your Mac.
