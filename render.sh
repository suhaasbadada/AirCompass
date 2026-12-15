#!/bin/sh
set -eu
cd "$(dirname "$0")"
cargo build --locked --release --manifest-path Core/Cargo.toml --target-dir .build/cargo
# Keep incompatible headers in /usr/local/include out of the Apple SDK.
sdk=$(xcrun --show-sdk-path)
mkdir -p .build
swiftc -Xcc -nostdinc -Xcc -isystem -Xcc "$(clang -print-resource-dir)/include" \
    -Xcc -isystem -Xcc "$sdk/usr/include" -F "$sdk/System/Library/Frameworks" \
    -import-objc-header Core/include/AirCompassCore.h \
    App/Cue.swift Tools/main.swift .build/cargo/release/libaircompass_core.a -o .build/render
.build/render
