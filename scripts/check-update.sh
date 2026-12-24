#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p target
stage=$(mktemp -d target/update.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
xcrun swiftc -j 1 -whole-module-optimization -parse-as-library -D ZUN_WORKSPACE_TEST \
    -target arm64-apple-macosx14.0 crates/zun-metal/src/InferenceGuard.swift \
    apps/zun-mac/*.swift apps/zun-mac/tests/UpdateSwap.swift -o "$stage/swap"
"$stage/swap" "$@"
