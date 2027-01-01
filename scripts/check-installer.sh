#!/bin/sh
# sh scripts/check-installer.sh NEW.zip OLD.zip TARGET_BUILD [CANDIDATE_SHA256]
# For a build newer than all pins, supply its independently verified release
# digest. Never derive this argument from the archive being tested.
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
stage=$(mktemp -d "${TMPDIR:-/tmp}/zun-installer.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
xcrun swiftc -parse-as-library -target arm64-apple-macosx14.0 \
    "$root/apps/zun-mac/StudioUpdate.swift" "$root/scripts/installer/Install.swift" \
    "$root/scripts/installer/Check.swift" -o "$stage/check"
"$stage/check" "$@"
