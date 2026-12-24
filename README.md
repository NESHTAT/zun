<div align="center">

**English** · [Русский](README.ru.md)

<img src="apps/zun-mac/Icon.svg" width="88" height="88" alt="ZUN">

# ZUN

**Local AI for Apple Silicon**

Choose a model, download it and chat offline on your Mac.

[Download for Mac](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.9) · [Website](https://zun.neshtat.ru/?lang=en) · [Memory calculator](https://zun.neshtat.ru/?lang=en#memory)

macOS 14+ · Apple Silicon · [Apache 2.0](LICENSE)

</div>

**Updating** · Open the fox menu or **Settings → About & updates**. From alpha.9, ZUN can find and verify a downloaded update again after restart. [How to upgrade](GUIDE.md#privacy-and-updates) without downloading your models again.

**GGUF profiles** · Choose a performance mode in chat or the fox menu. Compatible Qwen3 models support automatic context sizing up to 32K and an optional RAM prompt cache.

## Get started

1. Unzip the download, move **ZUN.app** to Applications and open it.
2. Pick a **Smart Select** recommendation or choose a model under **On this Mac**.
3. Once the model is ready, type a question and press **Enter**.

ZUN downloads the runtime with recommended models. **⌘K** searches chats. **⌘N** starts a new one.

**Terminal & apps** · Start a GGUF model and open **Local API → Connect other apps**. Copy the `curl` command or use the session’s URL, model ID and key in an OpenAI-compatible client.

**Alpha:** ad-hoc signed, not notarized by Apple. Macs with 8 GiB may have insufficient memory.

[User guide](GUIDE.md) · [Engine](ENGINE.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md)
