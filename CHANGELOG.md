# Changelog

**English** · [Подробная история на русском](CHANGELOG.ru.md)

## In development

- Mac settings group interface, history and model controls. Live monitoring uses monochrome graphs with gaps for missing samples and highlights serious or critical thermal states.

- The Downloads tab lists verified builds immediately and filters them locally as you type. Fetch Hub statistics on demand. Pick a destination directly in Downloads when no model folder is set.

- Mac chat makes more room for history. Find downloads, model suggestions, management, analytics and monitoring under More. Use + for photos and files.

- The new ribbon fox appears in the Mac app icon, menu, Quick, browser chat and website. A cut-out version keeps the crossing visible in the menu bar.

- Quick and both menu bar panels use a compact dark layout. Quick grows with the draft. The Mac and browser chats share monochrome send controls. The menu bar fox still turns orange when the server is online.

- The Mac chat now waits for the full final stream event before saving a reply. If the connection drops mid-event, the draft and received answer text remain available for retry.

- Session and lifetime cache hit rates now use only prompts with measured reuse. Earlier token totals are preserved; an unavailable rate appears as a dash.

- Keep valid streamed replies when the engine reports malformed optional timing, cache or DFlash statistics.

- Stopping a streamed reply now keeps all answer text already received, even when the last words have not yet appeared on screen.

- Show oMLX generation speed, prefill speed and first-token time from streamed usage when provided, including replies with reasoning.

- Add a 256K beta window for built-in Qwen4 and verify the actual window before accepting a session. Read engine decode and prefill speeds, first-token time and DFlash checks from streamed usage when available.

- Start with a guided first chat. The Qwen4 library card, chat, menu bar and browser share engine and reasoning settings, including Extra high, with a compatible local server.

- Hide or restore ZUN in the Dock and ⌘Tab without restarting the server. The menu bar fox stays available.

- Create, rename and edit project notes in place. Save a separate copy when the original note has changed.

- Choose the Qwen4 engine and reasoning level in compatible Workspace sessions. The Mac and browser chat share preferences. The selected model is used for context budgeting, warmup and chat.

- Save an individual answer as a local Markdown note in a new or existing project directly from chat.

- Search questions and completed replies within an open chat with ⌘F, including archived conversations.

- Link the current conversation without archiving it. Use ⇧⌘P to reopen the project of a linked chat.

- Search passages across a project's local copies (⇧⌘F) and edit a selection before appending it to the draft.

- Inspect the current request stage, source links and per-reply measurements in the Mac chat sidebar with ⇧⌘I.

- Browse reply versions and their continuations in a branch tree on Mac. JSON archives now retain shared prefixes even when the common reply has no alternate version.

- Settings → Models now keeps the settings sidebar in place. The compact Qwen4 menu shows a single memory warning, with context, profile and model controls close at hand. Updates and Quit are under **…**.

- Open local models from Finder without copying weights. Preview memory, validate GGUF tensor ranges and adjust launch settings from model cards.

- Open Monitoring from the chat sidebar to compare Mac load, available memory, GPU temperature when reported, model state and reply speed.

- Organize local document copies, instructions and archived chats in Projects (⇧⌘P). Search documents by name or text.

- Preview Markdown locally and copy individual code blocks. Chat and preview highlight Swift, Rust and Python.

- Open the local editor with ⇧⌘E, append replies, edit text beside chat and save a copy with ⌘S. Unsaved changes block update restarts.

- Choose a model in the message field, start it from the sidebar, and compare the recommended first download with other options. Local GGUF cards include the selected context and prompt cache in memory estimates.

- Search installed models from chat with ⇧⌘M. Compare engine, context and estimated launch memory where available.

- GGUF Auto considers CPU load and estimated memory headroom at launch. Chat settings and the browser explain the choice.

- Inspect the largest app processes from the Qwen4 memory meter and switch to an app to save work before quitting it yourself.
- Review passages from up to eight local PDFs, text files and code sources. Optional seven-day chat insights keep daily counters on this Mac.

- Qwen4 shows how much memory to free and can wait up to 15 minutes for one guarded launch without sending the draft.
- Compatible Qwen3 GGUF files gain an automatic prompt cache and experimental Q8_0 KV storage. FP16 admission budgets remain in force.
- Open the current chat in Quick with an optional ⌥Space shortcut. Workspace replies show how many earlier pairs were omitted.
- Reduce work in hidden windows and share browser updates across ready tabs.

## 0.1.0-alpha.16

- The menu bar fox shows the active server port on hover. Open the menu to see session requests and output tokens when reported.

One Apple Silicon download includes compact Mac and browser chat, the menu bar fox, GGUF and Qwen4 Mirai-M. Models and optional service settings stay on your Mac.

- Choose Auto, Quiet, Balanced or Max in chat, the menu bar or a browser tab before starting GGUF or Qwen4. The Qwen4 memory bar compares available memory with the launch threshold, not peak use.
- In Chat parameters → Profile, choose Auto or 4K–32K for compatible Qwen3 GGUF files. The RAM estimate includes the optional prompt cache (up to 1 GiB).
- Click the chart below a reply for token reuse, time to first text and sampled GPU peak when available. Qwen4 reports DFlash verification passes when used. Approximate generation rates are marked ≈.
- Saved chats and JSON exports now preserve answer versions. Browser tabs need history access to switch versions.
- When text arrives in a burst, chat catches up immediately and animates the last few words. Browser tabs no longer split the whole answer into words on every frame.
- Compare file size, estimated RAM and headroom for a 4K context before downloading a Qwen3 model. Orange shows missing memory. Hover over the download in chat for speed and estimated time remaining.
- Find Qwen4 in verified search. The built-in Metal runtime needs macOS 27+, 32 GiB RAM, 22 GiB available at launch and 34 GB of free storage.
- Review dictated text before sending. Updates wait for drafts, attachments and active sessions.
- macOS 14+ for GGUF. Ad-hoc signed, not notarized by Apple.

## [0.1.0-alpha.15](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.15)

- ZUN now uses macOS thermal status when direct sensor readings are unavailable for Qwen. Memory and overheating checks stay active.
- Choose **Find a verified model** or **Suggest for this Mac**. The library shows installed models. Search shows pinned builds with Hugging Face repository downloads and likes. A dash means no data.
- [Mac calculator](https://zun.neshtat.ru/?lang=en#memory) · M5 Ultra · Top 3 by parameters, context or RAM.

## [0.1.0-alpha.14](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.14)

- Install future updates from the fox menu. ZUN checks for unsaved work and restores the previous app if the replacement fails to launch.
- Smart Select keeps a 4B recommendation over a smaller local copy when the Mac has room. Balanced GGUF workers stop busy-waiting between jobs.

## [0.1.0-alpha.13](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.13)

- Start Qwen3 and other compatible GGUF models directly from chat. ZUN includes the runtime and automatically restores missing components, even offline.
- Download Qwen4 Mirai-M from Other options or Models on supported Macs. Resume after restarting ZUN, verify the files and open chat with your draft intact.
- Share the built-in Metal session across chat, menu bar, browser and local API. Balanced adapts to GPU temperature. Includes 128K context, DFlash and in-memory prefix reuse.

## [0.1.0-alpha.12](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.12)

- Download a compatible GGUF from the library and go straight to chat. ZUN prepares llama.cpp and verifies the file. The first message starts the model.
- Keep your draft and any newer model selection, including across pause and resume in the same session.

## [0.1.0-alpha.11](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.11)

- Share theme and GGUF mode between Mac and browser. Open Mac settings, models and server controls from the new sidebar.
- Allow read-only access to earlier chats from Mac settings. Search titles and preview chats without replacing a draft.

## [0.1.0-alpha.10](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.10)

- Start with one model recommendation and a clear download size. Get specific help when memory or disk space runs low.
- Start an editable draft in Mac or browser chat. The Mac sidebar links to chat history settings when saving is off.

## [0.1.0-alpha.9](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.9)

- Settings opens the same model library as chat. New rounded tabs, steadier chat controls and an update indicator in Settings.
- Recheck and reuse a verified ZIP after restarting ZUN. The app still lets you replace it manually in Finder.

## [0.1.0-alpha.8](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.8)

- Check the ZUN website first, with GitHub Releases as a fallback. About & updates shows the source and time of the last successful check.

## [0.1.0-alpha.7](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.7)

- See updates in the fox menu without a pop-up interrupting chat. Manage daily checks and see the last successful check in Settings.
- Review localized notes, follow or cancel the download, verify the ZIP and follow Finder instructions in one window. Installation is manual.

## [0.1.0-alpha.6](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.6)

- Choose Auto, Quiet, Balanced or Max for GGUF from chat or the fox menu. Changes apply on the next model launch.
- Set compatible Qwen3 context from 4K to 32K or let Auto choose. Optional prompt caching in RAM is off by default.
- Memory checks account for context and cache. Updated the jump-to-latest button on Mac and in the browser.

## [0.1.0-alpha.5](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.5)

- Connect Terminal and OpenAI-compatible apps to the same GGUF model as chat. Idle unloading pauses while sharing.
- Toggle thinking for Smart Select Qwen3 models. Server chat defaults to 1,024 output tokens, adjustable up to 2,048.
- Pass the session key over stdin, disable slot inspection and clear unchanged key copies after 60 seconds.
- Move external runtime options and logs to expert settings. Refresh browser chat and show an orange fox when ready.
- Download updates with progress, cancellation and size and SHA-256 checks. Installation remains manual.

## [0.1.0-alpha.4](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.4)

Search conversations, reuse verified local Qwen3 files, create profiles from templates and check memory before GGUF and MLX requests.

## [0.1.0-alpha.3](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.3)

Renamed ZUN Studio to ZUN and updated the fox icon while keeping settings and model locations.

## [0.1.0-alpha.2](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.2)

Combined chat, settings and library in one window. Added task-aware recommendations and resumable downloads.

## [0.1.0-alpha.1](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.1)

First Apple Silicon preview: local catalog, Inkling memory planner and Safetensors inspection.
