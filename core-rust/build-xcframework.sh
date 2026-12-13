#!/bin/bash
# 编译 iAutoJS Rust 跨版本协议与免电脑自激活静态库并打包 IAutoDeviceFFI.xcframework
set -euo pipefail

export IPHONEOS_DEPLOYMENT_TARGET="15.0"

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

echo "==> 编译 Rust 静态库 (aarch64-apple-ios, release, minOS 15.0)"
cargo build --release --target aarch64-apple-ios

echo "==> 打包 IAutoDeviceFFI.xcframework"
OUT_XCF="$ROOT/../ios/Frameworks/IAutoDeviceFFI.xcframework"
rm -rf "$OUT_XCF"
mkdir -p "$(dirname "$OUT_XCF")"

xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/release/libiauto_idevice_ffi.a \
  -headers include \
  -output "$OUT_XCF"

echo "==> IAutoDeviceFFI.xcframework 构建完成: $OUT_XCF"
