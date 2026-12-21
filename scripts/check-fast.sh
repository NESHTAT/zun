#!/bin/sh
# Synthetic checks only. Run from any directory; never opt into ignored tests.
set -eu
cd "$(dirname "$0")/.."

build() {
    if [ -n "${ZUN_BUILD_GUARD:-}" ]; then
        python3 -I "$ZUN_BUILD_GUARD" --release-build cargo +stable "$@"
    elif [ "$(uname -s)" = Darwin ]; then
        taskpolicy -b nice -n 15 cargo +stable "$@"
    else
        nice -n 15 cargo +stable "$@"
    fi
}

cargo +stable fmt --all -- --check
build clippy --workspace --locked --all-targets --all-features --no-deps -j 1 -- -D warnings
build test --workspace --locked -j 1 -- --test-threads=1
