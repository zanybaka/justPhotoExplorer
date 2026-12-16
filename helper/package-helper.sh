#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p helper/vendor
out=$(mktemp -d "$PWD/helper/vendor/stage.XXXXXX")
trap 'rm -rf "$out"' EXIT
python3 helper/native/prepare.py "$out"
mkdir -p "$out/MacOS"
swiftc -target arm64-apple-macos15.0 -O -whole-module-optimization \
    -I "$out/include" -import-objc-header helper/native/USB.h \
    Sources/PhotoExplorerLink/LinkProtocol.swift helper/native/*.swift \
    "$out/Frameworks/libimobiledevice-1.0.6.dylib" "$out/Frameworks/libplist-2.0.12.dylib" \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' -o "$out/MacOS/PhotoLink"
"$out/MacOS/PhotoLink" < /dev/null
rm -rf helper/vendor/native
mv "$out" helper/vendor/native
