#!/bin/sh
set -eu

# Xcode launched from Finder doesn't inherit the shell's rustup path.
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
build="$TARGET_TEMP_DIR/cargo"
set --
for arch in $ARCHS; do
    case "$PLATFORM_NAME:$arch" in
        iphoneos:arm64) target=aarch64-apple-ios ;;
        iphonesimulator:arm64) target=aarch64-apple-ios-sim ;;
        iphonesimulator:x86_64) target=x86_64-apple-ios ;;
        *) echo "error: Unsupported Rust platform: $PLATFORM_NAME $arch" >&2; exit 1 ;;
    esac
    cargo build --locked --release --manifest-path "$SRCROOT/Core/Cargo.toml" \
        --target "$target" --target-dir "$build"
    set -- "$@" "$build/$target/release/libaircompass_core.a"
done
xcrun lipo -create "$@" -output "$DERIVED_FILE_DIR/libaircompass_core.a"
