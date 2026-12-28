#!/usr/bin/env bash
# Build libzjm_ffi static libs for iOS device + simulator, package into ZjmFfi.xcframework,
# and generate Swift UniFFI bindings into ios/Generated/.
# Run on macOS (e.g. erik-mbp) with Xcode, Rust iOS targets, and Zig 0.17.1.
set -euo pipefail

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$here"

PROFILE="${PROFILE:-release}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-18.0}"
CARGO_FLAG=""
if [ "$PROFILE" = "release" ]; then
  CARGO_FLAG="--release"
fi

OUT_GEN="$here/ios/Generated"
OUT_XCF="$here/ios/Frameworks/ZjmFfi.xcframework"
STAGE="$here/target/ios-xcf-stage"

rm -rf "$OUT_GEN" "$OUT_XCF" "$STAGE"
mkdir -p "$OUT_GEN" "$here/ios/Frameworks" "$STAGE/headers"

echo "==> Building zjm-ffi for aarch64-apple-ios ($PROFILE)"
cargo build -p zjm-ffi --lib --target aarch64-apple-ios $CARGO_FLAG

echo "==> Building zjm-ffi for aarch64-apple-ios-sim ($PROFILE)"
cargo build -p zjm-ffi --lib --target aarch64-apple-ios-sim $CARGO_FLAG

echo "==> Generating Swift UniFFI bindings"
cargo run -p zjm-ffi --features bindgen-cli --bin uniffi-bindgen -- \
  generate --library "$here/target/aarch64-apple-ios-sim/$PROFILE/libzjm_ffi.a" \
  --language swift \
  --out-dir "$OUT_GEN"

cp "$OUT_GEN"/zjm_ffiFFI.h "$STAGE/headers/"
cp "$OUT_GEN"/zjm_ffiFFI.modulemap "$STAGE/headers/module.modulemap"

echo "==> Creating ZjmFfi.xcframework"
xcodebuild -create-xcframework \
  -library "$here/target/aarch64-apple-ios/$PROFILE/libzjm_ffi.a" \
  -headers "$STAGE/headers" \
  -library "$here/target/aarch64-apple-ios-sim/$PROFILE/libzjm_ffi.a" \
  -headers "$STAGE/headers" \
  -output "$OUT_XCF"

echo "==> Done: $OUT_XCF + $OUT_GEN/zjm_ffi.swift"
