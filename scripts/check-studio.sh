#!/bin/sh
# Offline Studio tests: temporary fixtures and URLProtocol, no model or GPU.
set -eu
cd "$(dirname "$0")/.."
python3 -I apps/zun-mac/tests/fermion_worker_test.py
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

build xcrun swiftc -D ZUN_WORKSPACE_TEST -j 1 -whole-module-optimization -parse-as-library \
    -target arm64-apple-macosx14.0 crates/zun-metal/src/InferenceGuard.swift \
    apps/zun-mac/*.swift apps/zun-mac/tests/MLXBundleTests.swift -o "$stage/check"
taskpolicy -b nice -n 15 "$stage/check"
mkdir -m 700 "$stage/restart"
for phase in write read; do
    taskpolicy -b nice -n 15 "$stage/check" --project-restart "$phase" "$stage/restart"
done
