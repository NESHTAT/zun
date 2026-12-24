#!/bin/sh
set -eu
name=llama-b13521-bin-macos-arm64.tar.gz
source=${ZUN_LLAMA_ARCHIVE:-target/$name}
target=$1/$name
if [ -f "$source" ]; then
    cp "$source" "$target"
else
    curl --proto '=https' --proto-redir '=https' --fail --location --silent --show-error \
        --retry 3 --max-time 180 --output "$target" \
        "https://github.com/ggml-org/llama.cpp/releases/download/b13521/$name"
fi
expected=a39493159cef2d01ed895a337104afaa774d7f57fc2d93097a0f0469fa2aa506
test "$(shasum -a 256 "$target" | cut -d ' ' -f1)" = "$expected" || {
    echo "GGUF runtime checksum mismatch" >&2
    exit 1
}
/usr/bin/tar -xOzf "$target" llama-b13521/LICENSE > "$1/Notices/llama.cpp.txt"
