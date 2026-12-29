#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p target
stage=$(mktemp -d target/studio.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/ZUN.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources"
cp apps/zun-mac/Info.plist "$contents/Info.plist"
cp LICENSE "$contents/Resources/LICENSE"
cp apps/zun-mac/mlx_worker.py "$contents/Resources/"
if [ -f ../scripts/model_profiles.json ]; then
    cmp ../scripts/model_profiles.json scripts/model_profiles.json
fi
cp scripts/model_profiles.json "$contents/Resources/"
mkdir "$contents/Resources/Web"
cp apps/zun-web/index.html apps/zun-web/chat.css apps/zun-web/chat.js apps/zun-web/mark.svg apps/zun-web/onyx.svg apps/zun-web/Inter.ttf "$contents/Resources/Web/"
cp docs/inter-LICENSE.txt "$contents/Resources/"
plutil -lint "$contents/Info.plist"

build() {
    if [ -n "${ZUN_BUILD_GUARD:-}" ]; then
        python3 -I "$ZUN_BUILD_GUARD" --release-build "$@"
    else
        taskpolicy -b nice -n 15 "$@"
    fi
}

export MACOSX_DEPLOYMENT_TARGET=14.0
sh apps/zun-cli/build-worker.sh target/release
if [ "${ZUN_PACKAGE:-0}" = 1 ]; then
    sep=$(printf '\037')
    sysroot=$(rustc +stable --print sysroot)
    export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=cargo${sep}--remap-path-prefix=$PWD=project${sep}--remap-path-prefix=$sysroot=rust"
fi
build cargo +stable build -p zun-cli --features compiled-worker --release --locked -j 1 --target-dir target
cp target/release/zun "$contents/Helpers/zun"
cp target/release/zun-metal-worker "$contents/Helpers/zun-metal-worker"
sdk=$(xcrun --sdk macosx --show-sdk-path)
bin=$(dirname "$(xcrun --find swift-frontend)")
target=arm64-apple-macosx14.0
. scripts/studio-object.sh
studio_object ZunStudio apps/zun-mac/*.swift crates/zun-metal/src/InferenceGuard.swift
build "$bin/clang" "$stage"/objects/*.o -isysroot "$sdk" -target "$target" \
    -L "$bin/../lib/swift/macosx" -L "$sdk/usr/lib/swift" -rpath /usr/lib/swift \
    -o "$contents/MacOS/ZunStudio"

icons="$stage/Studio.iconset"
mkdir "$icons"
sips -s format png -z 192 192 docs/mark.svg --out "$contents/Resources/Fox.png" >/dev/null
for side in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [ "$scale" = 2 ]; then suffix="@2x"; fi
        pixels=$((side * scale))
        sips -s format png -z "$pixels" "$pixels" apps/zun-mac/Icon.svg \
            --out "$icons/icon_${side}x${side}$suffix.png" >/dev/null
    done
done
build /usr/bin/iconutil -c icns "$icons" -o "$contents/Resources/Studio.icns"
if [ "${ZUN_PACKAGE:-0}" = 1 ]; then
    python3 -I apps/zun-mac/notices.py "$contents/Resources/Notices"
    sh apps/zun-mac/bundle-gguf.sh "$contents/Resources"
fi
codesign --force --sign - "$contents/Helpers/zun"
if [ -n "${ZUN_QWEN4_WORKER:-}" ]; then
    test "${ZUN_PACKAGE:-0}" = 1
    cp "$ZUN_QWEN4_WORKER/zun-qwen4" "$contents/Helpers/zun-qwen4"
    cp -R "$ZUN_QWEN4_WORKER/Notices" "$contents/Resources/Notices/Qwen4"
    codesign --force --sign - "$contents/Helpers/zun-qwen4"
fi
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
dest="target/ZUN.app"
if [ -e "$dest" ]; then
    test "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")" = ru.neshtat.zun.studio
    mv "$dest" "$stage/previous.app"
fi
if ! mv "$app" "$dest"; then
    if [ -d "$stage/previous.app" ]; then mv "$stage/previous.app" "$dest"; fi
    exit 1
fi
echo "Built $dest"
