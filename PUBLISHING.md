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

Before merging a release, run `python3 -I scripts/release-feed.py <artifact-directory> <public-notes.md>` on the verified ZIP and checksum file. Commit `docs/releases.json` with the website. Compare the staged GitHub asset digest and size with this file. Publish the exact staged assets as soon as the source tree is verified on `main`. Verify the live feed after Pages deploys.

GitHub Pages publishes `main:/docs` on merge. Review both languages, mobile layout, the memory calculator and anonymous download links to the exact release. To roll back, restore the previous `docs/` in a new PR.

## macOS package

Use a verified `main` commit on Apple Silicon. Match versions in `Cargo.toml`, `Cargo.lock`, `apps/zun-mac/Info.plist`, the changelog and download links. Install stable Rust with `rust-docs`, Command Line Tools and Python 3. After checks, build in a fresh directory:

```sh
set -eu
ZUN_PACKAGE=1 sh apps/zun-mac/build.sh
app="target/ZUN.app"
python3 -I scripts/verify-studio.py "$app"
out=$(mktemp -d target/release-check.XXXXXXXX)
version=$(plutil -extract CFBundleGetInfoString raw "$app/Contents/Info.plist" | awk '{print $NF}')
zip="ZUN-$version-macos-arm64.zip"
ditto -c -k --keepParent "$app" "$out/$zip"
(
  cd "$out"
  cp "$zip" "ZUN-Studio-$version-macos-arm64.zip"
  shasum -a 256 *.zip > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
  ditto -x -k "$zip" unpacked
)
python3 -I scripts/verify-studio.py "$out/unpacked/ZUN.app"
```

The verifier checks layout, resources, identity, signatures and common private path and key markers without running the app. Inspect `Contents/Resources/Notices`, check that no weights or secrets slipped in and test the unpacked app. An ad-hoc signature is not Apple notarization.

After release approval, tag the verified SHA `vMAJOR.MINOR.PATCH`. Use `-alpha.N` and **Pre-release** for previews. Attach both ZIP names for updater compatibility, `SHA256SUMS.txt`, requirements and limitations. Download anonymously and repeat verification. Roll back links rather than moving tags.
