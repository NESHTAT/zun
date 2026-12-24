# Security

**English** · [Русский](SECURITY.ru.md)

[Report a vulnerability privately](https://github.com/NESHTAT/zun/security/advisories/new). Include the tag or commit, macOS version, chip, impact and a minimal synthetic example. Keep private paths, credentials, conversations and weights out of reports and public issues.

## What goes where

- **Update and restart** requires a matching GitHub release digest, an intact ZIP, the expected bundle ID and version, and a valid code signature. Alpha signatures are ad hoc: they check integrity, not developer identity. The old bundle stays available until the replacement launches. The app does not request administrator privileges.

- **Chat** runs locally. Optional history, exported JSON and profile instructions are plaintext. Treat exports as private. Disabling history does not delete existing files.
- **Search and downloads** match queries locally and contact Hugging Face for matching repository counters and requested model files. Chat content and profile instructions are not search inputs. Release builds include a pinned GGUF runtime. Only source builds without the bundled archive fetch it from GitHub. Update checks and ZIP downloads contact GitHub.
- **Local API** binds to `127.0.0.1:8003` for GGUF and Qwen4 Mirai-M. The server receives a per-launch key over stdin. Share it only with trusted local clients. ZUN marks clipboard copies as sensitive and clears its unchanged copy after a minute. Clipboard managers may retain copies. Stop the server to invalidate the key. Do not forward the port.
- **Browser chat** is opt-in. The opening URL fragment grants access to the current conversation and is removed by the page. Do not share that link. Disable web access from the fox menu to disconnect all tabs.
- Connected tabs can change the theme and performance mode. Enabling browser history access on Mac also allows them to read past and imported conversations. Turning it off blocks new reads but cannot recall copies already made.
- **Model files and runtimes** have their own trust requirements. Checksums and layout checks do not establish publisher trust. External executables run with your account’s privileges.

ZUN is in alpha. Report the exact release and, if possible, reproduce against `main`.
