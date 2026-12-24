#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${ZUN_QWEN4_WORKER:?Set the path to the signed worker and Notices directory}"
worker="$ZUN_QWEN4_WORKER/zun-qwen4"
codesign --verify --strict "$worker"
expected=147f48ee6d67458afcf6656dcbad63fb9fab3d1c672ed4d4a6a11c68f7b4a7c6
test "$(shasum -a 256 "$worker" | cut -d ' ' -f1)" = "$expected" || {
    echo "Unexpected Qwen4 worker; review the new build before updating its digest" >&2
    exit 1
}
version=$(plutil -extract CFBundleGetInfoString raw apps/zun-mac/Info.plist)
version=${version#ZUN }
out="target/release-$version"
test ! -e "$out"
ZUN_PACKAGE=1 sh apps/zun-mac/build.sh
python3 -I scripts/verify-studio.py target/ZUN.app
stage=$(mktemp -d target/package.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/dist"
zip="ZUN-$version-macos-arm64.zip"
ditto -c -k --keepParent target/ZUN.app "$stage/dist/$zip"
ditto -x -k "$stage/dist/$zip" "$stage/unpacked"
python3 -I scripts/verify-studio.py "$stage/unpacked/ZUN.app"
cp "$stage/dist/$zip" "$stage/dist/ZUN-Studio-$version-macos-arm64.zip"
(
    cd "$stage/dist"
    shasum -a 256 *.zip > SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)
mv "$stage/dist" "$out"
