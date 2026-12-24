#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p target
stage=$(mktemp -d target/workspace.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
set -- crates/zun-metal/src/InferenceGuard.swift apps/zun-mac/*.swift
cp apps/zun-mac/tests/Workspace.swift "$stage/WorkspaceSmoke.swift"
cp -R apps/zun-web "$stage/Web"
if [ "${ZUN_TEST_CLEAN_INSTALL:-0}" = 1 ]; then
    cp target/ZUN.app/Contents/Resources/llama-b13521-bin-macos-arm64.tar.gz "$stage/"
    export ZUN_TEST_RUNTIME="$PWD/$stage/Runtime"
fi
taskpolicy -b nice -n 15 xcrun swiftc -j 1 -whole-module-optimization -parse-as-library -D ZUN_WORKSPACE_TEST \
    -target arm64-apple-macosx14.0 "$@" "$stage/WorkspaceSmoke.swift" -o "$stage/workspace"
taskpolicy -b nice -n 15 "$stage/workspace" -AppleLanguages '(ru)'
