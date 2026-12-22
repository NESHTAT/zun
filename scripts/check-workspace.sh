#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p target
stage=$(mktemp -d target/workspace.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
set -- crates/zun-metal/src/InferenceGuard.swift
for source in apps/zun-mac/*.swift; do
    if [ "${source##*/}" != Studio.swift ]; then set -- "$@" "$source"; fi
done
taskpolicy -b nice -n 15 xcrun swiftc -j 1 -whole-module-optimization -parse-as-library -D ZUN_WORKSPACE_TEST \
    -target arm64-apple-macosx14.0 "$@" apps/zun-mac/tests/Workspace.swift -o "$stage/workspace"
taskpolicy -b nice -n 15 "$stage/workspace" -AppleLanguages '(ru)'
