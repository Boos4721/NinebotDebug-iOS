#!/usr/bin/env bash
set -euo pipefail

# Keep Xcode's target SDK flags out of the host tools used by Meson and QEMU.
export PATH="${TFT_TOOLS_BIN:+$TFT_TOOLS_BIN:}/opt/homebrew/bin:/usr/local/bin:$PATH"
root=${TFT_QEMU_BUILD_ROOT:-$SRCROOT/build/tft-qemu}
for arch in $ARCHS; do
  env -i HOME="$HOME" TMPDIR="$TMPDIR" PATH="$PATH" DEVELOPER_DIR="$DEVELOPER_DIR" \
    TFT_QEMU_BUILD_ROOT="$root" "$SRCROOT/Scripts/build-tft-qemu.sh" "$PLATFORM_NAME" "$arch"
done
for name in NinebotTFTQEMU NinebotTFTJIT; do
  output="$BUILT_PRODUCTS_DIR/$name.framework"
  inputs=()
  for arch in $ARCHS; do
    framework="$root/$PLATFORM_NAME-$arch/$name.framework"
    inputs+=("$framework/$name")
  done
  ditto "$framework" "$output"
  if [[ ${#inputs[@]} -gt 1 ]]; then
    xcrun lipo -create "${inputs[@]}" -output "$output/$name"
    codesign --force --sign - "$output"
  fi
done
