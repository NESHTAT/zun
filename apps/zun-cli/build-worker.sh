#!/bin/sh
# Build the arm64 helper next to a CLI compiled with --features compiled-worker.
set -eu
dest=${1:?expected destination directory}
mkdir -p "$dest"
dest=$(cd "$dest" && pwd)
cd "$(dirname "$0")/../.."
stage=$(mktemp -d "$dest/.worker.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT

build() {
    if [ -n "${ZUN_BUILD_GUARD:-}" ]; then
        python3 -I "$ZUN_BUILD_GUARD" --release-build "$@"
    else
        taskpolicy -b nice -n 15 "$@"
    fi
}

# Emit exactly the source used by the interpreted CLI, including its entry point.
build cargo +stable run --locked -j 1 -p zun-metal --example worker_source -- "$stage/main.swift"
sdk=$(xcrun --sdk macosx --show-sdk-path)
bin=$(dirname "$(xcrun --find swift-frontend)")
target=arm64-apple-macosx14.0
fingerprint() {
    /usr/bin/shasum -a 256 < "$1" | cut -d ' ' -f 1
}

# Cache only the signed helper, never staging files. Rebuild if either the
# generated source, compilation recipe, platform or binary has changed.
worker="$dest/zun-metal-worker"
stamp="$dest/.worker-build"
source_hash=$(fingerprint "$stage/main.swift")
recipe_hash=$(fingerprint apps/zun-cli/build-worker.sh)
tools=$("$bin/swift-frontend" -version)
sdk_build=$(xcrun --sdk macosx --show-sdk-build-version)
key="$source_hash $recipe_hash $tools $sdk $sdk_build $target ${MACOSX_DEPLOYMENT_TARGET:-}"
if [ -f "$stamp" ] && [ -f "$worker" ] && [ -x "$worker" ] && [ ! -L "$worker" ] &&
    [ "$(cat "$stamp")" = "$key $(fingerprint "$worker")" ] &&
    codesign --verify --strict "$worker"; then
    echo "Reusing verified zun-metal-worker"
    exit 0
fi
build "$bin/swift-frontend" -frontend -c "$stage/main.swift" \
    -module-name ZunMetalWorker -target "$target" -sdk "$sdk" -enable-objc-interop \
    -whole-module-optimization -Onone -file-prefix-map "$stage=worker" -o "$stage/worker.o"
build "$bin/clang" "$stage/worker.o" -isysroot "$sdk" -target "$target" \
    -L "$bin/../lib/swift/macosx" -L "$sdk/usr/lib/swift" -rpath /usr/lib/swift \
    -o "$stage/zun-metal-worker"
codesign --force --sign - "$stage/zun-metal-worker"
codesign --verify --strict "$stage/zun-metal-worker"
printf '%s\n' "$key $(fingerprint "$stage/zun-metal-worker")" > "$stage/stamp"
mv "$stage/zun-metal-worker" "$worker"
mv "$stage/stamp" "$stamp"
