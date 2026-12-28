# Publishing ZUN

[Standards](https://github.com/NESHTAT/.github/blob/main/STANDARDS.md) · [Repository](https://github.com/NESHTAT/zun) · [Website](https://zun.neshtat.ru/) · [Releases](https://github.com/NESHTAT/zun/releases)

Check the first-run experience: choose a model, download it, start a chat and connect a local client. Weights ship separately.

## Source

`python3 -I scripts/download-count.py` reads public GitHub release counts for packages, excluding checksums. These are downloads, not unique users.

In a clean checkout, follow the [README](README.md) and run the [checks](CONTRIBUTING.md). Verify the CLI without weights:

```sh
empty=$(mktemp -d)
ZUN_MODELS="$empty" cargo +stable run --locked -j 1 -p zun-cli -- ls
rmdir "$empty"
```

Expect an empty JSON catalog. Record the SHA, platform, passed and skipped checks in the PR. Review authorship, licenses, history and tracked files for private data. Confirm publication with the owner.

## Website

Merge the verified application source first, keeping the previous public downloads in both READMEs and Pages. Prepare `docs/releases.json` locally with `python3 -I scripts/release-feed.py <artifact-directory> <public-notes.md>`. Once the approved GitHub release is public, update the site and both README download links in a follow-up PR. Run `python3 -I scripts/check-site.py --published` to compare the anonymous GitHub asset sizes and digests against the feed. Wait for Public downloads CI before merging. Verify the live feed after Pages deploys.

GitHub Pages publishes `main:/docs` on merge. Review both languages, mobile layout, the memory calculator and anonymous download links to the exact release. To roll back, restore the previous `docs/` in a new PR.

## macOS package

Use a verified `main` commit on Apple Silicon. Match versions in `Cargo.toml`, `Cargo.lock`, `apps/zun-mac/Info.plist`, the changelog and download links. Install stable Rust with `rust-docs`, Command Line Tools and Python 3. After checks, build in a fresh directory:

Build **one** package for all users. Point `ZUN_QWEN4_WORKER` at the reviewed signed worker directory with its Notices. The CI fixture does not include that worker and must never be published.

The packager, unpacked app verifier and release feed generator share `scripts/qwen4-worker.sha256`. Change this pin only after reviewing a new worker. The feed generator rejects duplicate ZIP entries and requires exactly one matching line for each ZIP name in `SHA256SUMS.txt`.

```sh
export ZUN_QWEN4_WORKER=/path/to/verified-worker-directory
sh scripts/package-mirai.sh
ZUN_TEST_CLEAN_INSTALL=1 sh scripts/check-workspace.sh
```

Use the output in `target/release-<version>/` for the website, GitHub and local installs. Do not rebuild for a particular user. The older `ZUN-Studio` filename is a byte-for-byte copy for legacy clients. Feed generation rejects differing archives, a private build marker or a missing Qwen4 helper.

The verifier checks layout, resources, identity, signatures and common private path and key markers without running the app. Inspect `Contents/Resources/Notices`, check that no weights or secrets slipped in and test the unpacked app. An ad-hoc signature is not Apple notarization.

After release approval, tag the verified SHA `vMAJOR.MINOR.PATCH`. Use `-alpha.N` and **Pre-release** for previews. Attach both ZIP names for updater compatibility, `SHA256SUMS.txt`, requirements and limitations. Download anonymously and repeat verification. Roll back links rather than moving tags.
