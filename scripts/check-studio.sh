#!/bin/sh
# Offline Studio tests: temporary fixtures and URLProtocol, no model or GPU.
set -eu
cd "$(dirname "$0")/.."
mkdir -p target
stage=$(mktemp -d target/check-studio.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT

build() {
    if [ -n "${ZUN_BUILD_GUARD:-}" ]; then
        python3 -I "$ZUN_BUILD_GUARD" --release-build "$@"
    else
        taskpolicy -b nice -n 15 "$@"
    fi
}

sdk=$(xcrun --sdk macosx --show-sdk-path)
bin=$(dirname "$(xcrun --find swift-frontend)")
target=arm64-apple-macosx14.0
set -- crates/zun-metal/src/InferenceGuard.swift
for source in apps/zun-mac/*.swift; do
    case "${source##*/}" in
        Studio.swift|UpdateNotice.swift|ChatWindow.swift|Settings.swift|Views.swift|ModelLibrary.swift|SystemStats.swift) continue ;;
    esac
    set -- "$@" "$source"
done
. scripts/studio-object.sh
studio_object CheckStudio "$@" apps/zun-mac/tests/MLXBundleTests.swift
build "$bin/clang" "$stage"/objects/*.o -isysroot "$sdk" -target "$target" \
    -L "$bin/../lib/swift/macosx" -L "$sdk/usr/lib/swift" -rpath /usr/lib/swift \
    -o "$stage/check"
taskpolicy -b nice -n 15 "$stage/check"
