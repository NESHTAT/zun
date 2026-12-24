#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
stage=$(mktemp -d target/update.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
old=$1
feed=$2
new=$3
shift 3
sources=apps/zun-mac
github=${1:-}
set -- crates/zun-metal/src/InferenceGuard.swift
for source in "$sources"/*.swift; do
    case "${source##*/}" in
        Studio.swift|UpdateNotice.swift|ChatWindow.swift|Settings.swift|Views.swift|ModelLibrary.swift|SystemStats.swift) continue ;;
    esac
    set -- "$@" "$source"
done
xcrun swiftc -j 1 -whole-module-optimization -parse-as-library -target arm64-apple-macosx14.0 \
    "$@" \
    "$sources/tests/UpdateSwap.swift" -o "$stage/swap"
"$stage/swap" "$old" "$feed" "$new" "$github"
