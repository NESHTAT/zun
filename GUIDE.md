# ZUN for Mac

**English** · [Русский](GUIDE.ru.md) · [Download](https://github.com/NESHTAT/zun/releases/tag/v0.1.0-alpha.15)

## First chat

**Development build:** ZUN starts without opening a window. Click the fox in the menu bar and choose **Open chat**. Closing the window keeps the fox available. Launching ZUN again leaves a closed chat closed.

**Using standalone oMLX alongside built-in Qwen4 (development build).** You can leave oMLX running on port 8002 with no model loaded. Before starting Qwen4, unload any model in oMLX. If ZUN cannot verify the server’s status, check oMLX and retry. ZUN does not stop that server for you.

**Built-in Qwen4 · development build.** Before starting Metal, open chat settings and choose **Context → 128K** (default) or **256K** (beta). Stop the model to change it. The window includes the reply. The 22 GiB launch check does not guarantee that a long document will fit. In reply details, engine time to first token can be shorter than time to visible text. An ≈ marks a client estimate; with reasoning enabled and no engine speed, the estimate is omitted.

1. On Apple Silicon with macOS 14+, download `ZUN-0.1.0-alpha.15-macos-arm64.zip`. The Studio archive is identical and supports older updaters. The app is ad-hoc signed, not notarized by Apple.
2. Unzip, move **ZUN.app** to Applications and open it. Use the fox in the menu bar to return to chat.

   In the development build, **Settings → Chat settings → Show ZUN in the Dock** also controls whether ZUN appears in ⌘Tab. Right-click the menu bar fox → **Settings** to restore it. Changing this setting does not stop the server.
3. Choose **Find a verified model** or **Suggest for this Mac**. The library shows installed models. Search shows pinned builds with Hugging Face repository downloads and likes. A dash means no data.

ZUN now uses macOS thermal status when direct sensor readings are unavailable for Qwen. Memory and overheating checks stay active.
4. Type a question and press **Enter**. **Shift+Enter** inserts a line break. Use **⌘K** to search and **⌘N** for a new conversation.

## Organize chats

**Edit project notes (development build).** In **Projects → Documents**, click the pencil to create a note or click the name of an existing copy. Enter a name and up to 1 MiB of text, then press **⌘S**. Only the project copy changes. Cancel asks before discarding edits. If the note changed or was removed while you were editing, choose **Save a copy** to keep your version separately.

**Qwen4 engine (development build, optional local server).** Open the engine menu in the model library, chat or menu bar. Select ZUN Metal for Mirai-M or oMLX for MLX-oQ4e-MTP. ZUN lists context sizes within the server’s reported limit for each model, up to 256K for oMLX. If your saved engine is unavailable, choose Auto or another available engine.

The Mac app and its browser chat share the selection and reasoning level (Off, Low, High, Extra high). Auto reuses a loaded Qwen4, otherwise preferring Metal when both are available. An explicit selection never silently switches to the other format. The next message uses the selected engine; switching releases the previous worker and its cache. Metal power profiles do not apply to oMLX. Avoid loading the same weights in the standalone server at the same time.

**Save a reply to a project (development build).** Click the folder with a plus below a current or archived reply. Choose a project or create one, name the note, then click **Save**. ZUN copies only the reply body (up to 1 MiB) into the local project library. Each save adds a separate Markdown note. The note persists even with chat history off or after deleting the chat. Open **⇧⌘P** to browse projects and **⇧⌘F** inside a project to search the notes.

**Find in chat (development build).** Open a current or archived chat, close the editor and press **⌘F**. Each matching message counts once. The bar shows a preview and highlights the selected message. Use **⌘G** for the next message and **⇧⌘G** for the previous one. Press **Esc** in the field to close. Search is local and excludes drafts, unfinished replies and reasoning.

**Reply activity (development build).** In a conversation, use **⇧⌘I** or the list button next to chat settings. The **Reply** tab shows the current stage, such as web search, context preparation or receiving text. Once a reply finishes, use the reply selector to inspect earlier answers. An archived chat shows only its own saved data. Missing metrics are omitted; ≈ marks estimated speed. Live stages are not saved in chat history.

**Monitoring (development build).** Open **Monitoring → Live** for up to 45 system-wide Mac readings, about two seconds apart. Available memory is a launch estimate. GPU temperature requires a sensor reading from the runtime. Missing values appear as gaps or dashes. The separate speed graph covers up to 45 completed replies in the current chat, one point per reply; ≈ marks an estimate. Switch to **System details** for CPU clusters and memory categories. Live samples stay in memory while the panel is visible.

**Projects (development build).** Open **⇧⌘P → New project**. Enter a name and optional instructions up to 8 KiB. **Add to draft** appends the instructions to the current draft and disables web lookup. Review before sending.

Choose **Find passages** (⇧⌘F) to search the text of the current project's saved copies. The search starts with your existing filter. Clear it to browse all passages or select one file. Click passages in the order you want, edit the selection (up to 8 KiB), then choose **Insert in draft**. ZUN adds numbered references without file names or paths, disables web search and waits for you to send.

Copy the editor contents or a local UTF-8 TXT, MD, CSV, Swift, Rust or Python file up to 1 MiB into Documents. Search within the project. **Append to editor** adds a copy to the end of the open document. Copies do not sync with originals. The library limit is 8 MiB including JSON overhead.

After the first reply, choose **Link current chat** under **Chats**, or use **Link archive** for a past conversation. Linking preserves your draft and does not add project text to model requests. Press **⇧⌘P** from a linked conversation to open its project. Otherwise ZUN remembers the last project in this window. To move a chat, unlink it first.

Links are stored with local history and excluded from exports. With history off, new links last until quit. Projects persist separately. Deleting a project removes its copies and instructions but keeps original files and chats.

**Editor (development build).** Press **⇧⌘E** to edit a document beside the chat. Narrow windows switch between the two views. The pencil below a reply appends its text to the open document. Open local UTF-8 TXT, MD, CSV, Swift, Rust or Python files up to 1 MiB. **⌘S** opens Save As. Hiding the editor retains the document in memory, even across chats. Save before quitting.

The editor is separate from chat history. **Add to draft** appends up to 8 KiB to the current chat, disables web lookup and leaves sending to you.

Switch to **Preview** for Markdown headings, lists, quotes, tables and fenced code. Use `swift`, `rust` or `python` after the opening fence for basic highlighting. The copy button copies the code without formatting. External images stay as text. Preview accepts up to 32 KiB and 256 Markdown lines. Swift, Rust and Python files use code view with the same byte limit. Larger files remain editable.

**Local sources (development build).** Drop up to eight documents into chat or select them with **+**. Combine PDFs with UTF-8 TXT, MD, CSV, Swift, Rust or Python files. Search all passages or filter by file, select matches and edit the excerpt before inserting it. A single short text file opens directly in the editor.

The draft receives just the reviewed excerpt (up to 8 KiB per insertion). Source labels use file numbers with PDF pages or text passage numbers, not paths or file names. Web lookup turns off. Nothing is sent until you submit. No persistent index is created. Sent text follows your history and browser settings. Combined limits: 32 MiB of files, 500 PDF pages and 4 MiB of extracted text. Scans without a text layer, locked PDFs and copying restrictions are not supported.

**Quick chat (development build).** Open **ZUN → Quick chat** or enable **⌥Space** in Settings. It shares the active conversation, model and draft. Paste text, choose Translate, Summarize, Proofread or Explain code, then review and press Enter. These buttons edit the draft only. Quick sends without web search. Esc hides the panel; the stop button cancels a running reply.

Choose **Summarize**, **Brainstorm** or **Make a plan** to start a draft. Add your text before sending. Chats are temporary by default. To keep them after quitting, enable **Settings → Save chats on this Mac**. This stores unencrypted text locally.

Use **…** beside a past chat to pin it, rename it or delete it. Pinned chats appear below the current conversation. **⌘K** searches both titles and messages. Clear the title to restore the first message as its label.

Names, pins and answer versions are included in JSON exports and saved across launches when local history is enabled. Use the arrows below an answer to switch branches. Each import is independent. Older archives without version links still open as separate chats. Deleting a chat while history is off only removes the in-memory copy.

**Branch navigator · development build.** Click the version counter (for example **1/3**) or **Branches** below a reply in the active Mac chat. The checkmark marks the current path. Choose a continuation by its question and reply preview. The previous path moves to history. You can browse with an unsent draft, but switching requires an empty composer and an idle chat. The navigator uses saved links, not text similarity.

**Chat context (development build, optional local server).** If older question–answer pairs are left out of a request, the Mac and browser show the count below that reply. The messages remain in the chat. Repeat any important details from earlier in the conversation.

## Models and memory

**Navigation (development build).** Open **Settings → Models** to browse the catalog without leaving settings. In the compact Qwen4 menu, the model name opens the catalog. The power button controls the server; play and stop load and unload the model. Click the context size to change it. Use **…** for updates and Quit.

**Open in place (development build).** Stop the active model and finish any downloads. Under **Models**, click **Open model…** or drag one file or folder from Finder. Choose a standalone GGUF v2/v3 or a supported Qwen4, ZUN or indexed MLX Safetensors folder. Select the whole folder rather than an individual shard. Check runtime availability and estimated memory before selecting. If a library switch is shown, confirming changes the folder ZUN scans for this session. No weights are copied and no prompt is sent.

GGUF import checks the tensor directory, alignment and file bounds. Split models, projectors, symlinks, unknown tensor encodings and directories beyond the first 32 MiB are not supported by this importer. Structural checks do not verify a publisher checksum or guarantee inference compatibility. Use the sliders on a GGUF card to adjust context and prompt cache; available choices depend on model metadata. Memory is rechecked at launch.

**If Qwen4 needs more memory (development build):** choose **How?** below the meter, open Activity Monitor and check the Memory tab. Save your work and quit unused apps with ⌘Q. The estimate already includes part of the file cache that macOS can reclaim. Adding the full cache to the available figure would count some pages twice. ZUN checks memory again when you start the model.

Choose **Start when memory is available** for a single launch attempt after two consecutive readings meet the threshold. This waits up to 15 minutes, even if another window covers the chat. Cancel in the card, leave the chat, switch models or close the window to stop waiting. Your draft is never submitted by the timer.

**[Qwen4 Mirai-M](MIRAI.md)** · Search for Qwen4 in **Find a verified model**. The meter shows the current estimate against the 22 GiB launch threshold. The download is 31.54 GB; allow 34 GB on disk. A paused download can resume after restarting ZUN. The built-in Metal engine needs macOS 27+, at least 32 GiB of unified memory and 22 GiB available to start. Balanced adjusts speed as the GPU warms. The 128K context includes both input and output.

**On this Mac** lists local files. **Download** searches Hugging Face. Choose a compatible single-file GGUF. ZUN checks the model and opens chat. The GGUF runtime is included, so existing compatible files also work offline. Press Enter to send your first question and start the model. If you select another model during the download, ZUN keeps that selection. MLX and external engines have separate runtime requirements. The built-in Rust/Metal engine supports experimental Inkling generation.

Recommendations are estimates. GGUF uses a 4,096-token context and a planning budget of file size plus 5 GiB. If startup is blocked, close memory-heavy apps or select a smaller model. **Auto** accounts for power and temperature at launch. In supported Qwen3 chats, **Think** shares the reply budget with the final answer.

**Source builds · GGUF and MLX:** Existing swap does not block launch. ZUN checks the model budget, memory pressure and temperature. Once loaded, a model can stay active during a memory warning. Critical pressure, less than 1 GiB available or serious thermal stress stops the session.

**GGUF performance:** Before launch, use the gauge in chat, the fox menu or browser settings. **Auto** selects **Quiet** on battery, in Low Power Mode or when warm; otherwise it selects **Balanced**. **Max** uses a larger processing batch. Stop the model to change mode. Changes apply at the next model start, independently of **Think**.

In the development build, **Auto** also selects **Quiet** when estimated headroom after context and cache is below 1 GiB or average CPU use reaches 75% during the launch checks. ZUN skips the CPU check if the interval is shorter than 200 ms or the readings are unavailable. See the reason in chat settings or hover over the browser mode control. The profile stays fixed until unload. These thresholds are selection rules, not measured power savings.

**Qwen3 context:** Before starting the model, open **Chat parameters → Profile → Context**. Compatible GGUF headers unlock 8K, 16K and 32K up to the file’s declared limit. The default is 4K. The estimate includes extra KV cache for longer windows. The choice applies to chat and API for that model until you quit ZUN.

**Auto context** selects the largest supported window that fits, reserving an extra 1 GiB before expanding beyond 4K. ZUN checks again just before launch. A manual selection is never silently reduced.

**Extra RAM cache** lets the GGUF server keep prompt state for reuse until it stops. Choose Off (default), Auto, 256, 512 or 1024 MiB. A fixed limit counts toward the estimate and may reduce Auto context. This is separate from the active conversation’s KV cache.

**Auto cache** chooses context first, then the largest cache that leaves at least 1 GiB of estimated headroom. It stays off if even 256 MiB would eat into that reserve. ZUN recalculates at launch and keeps the selected limit until the server stops.

**Q8_0 KV cache (experimental, development build).** Stop the model and enable Expert controls in the profile. For Qwen3 GGUF files with 128-dimensional keys and values, this switch requests Q8_0 for both tensors and enables Flash Attention. It is off by default. The profile compares estimated tensor sizes, not total RAM. Launch checks and Auto still budget for FP16. Speed, memory use and answer quality have not been verified on hardware. If startup fails, disable the switch and retry.

If the extra cache reduces Auto context or pushes a fixed window over the memory budget, the profile suggests the largest smaller cache that restores the window. Clicking the suggestion checks RAM again. The context setting stays unchanged.

## Chat insights (development build)

Open **Settings → Chat insights** for completed replies since opening ZUN. The optional seven-day chart stores daily counters on this Mac, without messages, file paths or model names. Select a bar for that date. Turning the option off deletes those counters. This is separate from saved chats and lifetime totals.

The cache percentage divides reused tokens by input tokens only for replies with reported cache data. A dash means no sample. First text measures when text appears in ZUN, not raw server latency. Direct API client traffic is not included.

## Terminal and other apps

Choose Qwen4 Mirai-M or a GGUF model, open **Local API**, start the server and click **Connect other apps**. Use **Copy** beside `curl` to run a sample request in Terminal. Copy the key separately when prompted. The prompt hides input.

| Client field | Value |
| --- | --- |
| Provider | OpenAI-compatible Chat Completions |
| Base URL | `http://127.0.0.1:8003/v1` |
| Model ID | Copy from Local API |
| API key | Copy from Local API |

The app and API share one generation slot. Clients supply their own message history. Closing chat leaves the server running; connecting clients pauses idle unloading. Stop the server to revoke access. Copy the new ID and key on each launch. A `401` usually means the key is missing or stale.

## Privacy and updates

**From alpha.14 onward**, use **Update and restart** in the fox menu. Moving from alpha.13 or earlier to alpha.14 still requires Finder. Keep a downloaded ZIP in its original Downloads subfolder so ZUN can verify it again.

**Chat in browser** shares the current conversation on this Mac. The theme changes across windows. Click the model name to select a performance mode for the next launch. Models, server controls and settings open in the Mac app.

To browse earlier conversations or switch answer versions, turn on **Settings → Show chat history in the browser** on Mac. Resuming a chat changes the active conversation on Mac and in connected tabs. This also covers imports. Saving chats to disk is a separate choice. Disable web access from the fox menu to disconnect tabs. See [Security](SECURITY.md).

ZUN checks [the ZUN website](https://zun.neshtat.ru/releases.json) daily. If the feed is unavailable or invalid, ZUN tries GitHub Releases. After both fail it retries in an hour. Hosts see your IP address; checks send no chats, model names or Mac specifications. ZIPs come from GitHub.

Open the fox menu to see an available update without interrupting chat. In **Settings → About & updates** you can see the last successful check and its source, disable daily checks or check manually, including a skipped version.

1. Save your chats, clear any draft, stop the model and disable browser access. Choose **Update and restart**. Closing the panel while downloading leaves installation for later.
2. ZUN matches the package with GitHub Releases, verifies its size, SHA-256, version, app identity and signature, then replaces the app. A failed launch triggers a rollback. If installation is blocked, use **Show ZIP** and unzip it in Finder.
3. Save any chats you need, stop the server and quit ZUN with **⌘Q**. Drag the new `ZUN.app` into the folder containing the old one and choose **Replace**. Open it and confirm the version in **About & updates**. Models stay in place.

Coming from an earlier version? Download the ZIP from [Releases](https://github.com/NESHTAT/zun/releases) if the updater is unavailable and follow step 3 after unzipping. Never run two copies at once.

[Build from source](ENGINE.md#zun-for-macos) · [Contributing](CONTRIBUTING.md) · [Releases](CHANGELOG.md)
