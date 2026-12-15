#!/bin/sh
set -eu
cd "$(dirname "$0")"
# Keep incompatible headers in /usr/local/include out of the Apple SDK.
sdk=$(xcrun --show-sdk-path)
mkdir -p .build
swiftc -Xcc -nostdinc -Xcc -isystem -Xcc "$(clang -print-resource-dir)/include" \
    -Xcc -isystem -Xcc "$sdk/usr/include" -F "$sdk/System/Library/Frameworks" \
    App/Cue.swift Tools/main.swift -o .build/render
.build/render
