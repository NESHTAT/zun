#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
stage=$(mktemp -d target/mirai.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Contents"
ln -s "$PWD/target/ZUN.app/Contents/Helpers" "$stage/Contents/Helpers"
set -- "${1:-Qwen4-35B-A3B-M}" crates/zun-metal/src/InferenceGuard.swift
model=$1
shift
xcrun swiftc -D ZUN_WORKSPACE_TEST -j 1 -whole-module-optimization -parse-as-library -target arm64-apple-macosx14.0 \
    "$@" apps/zun-mac/*.swift apps/zun-mac/tests/MiraiSmoke.swift -o "$stage/mirai"
"$stage/mirai" "$model"
