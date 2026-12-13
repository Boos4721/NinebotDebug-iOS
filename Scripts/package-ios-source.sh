#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
output=${1:-$root/dist/NinebotDebug-iOS-source.tar.gz}
downloads=${TFT_QEMU_BUILD_ROOT:-$root/build/tft-qemu}/downloads
mkdir -p "$(dirname -- "$output")"
work=$(mktemp -d "${TMPDIR:-/tmp}/ninebot-source.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Include only version-controlled build inputs and the exact, verified upstream archives.
git -C "$root" archive --format=tar HEAD -- .github Assets.xcassets NinebotDebug.xcodeproj \
  Sources Tests Scripts TFTEmulator LICENSE THIRD_PARTY_NOTICES.md README.md Info.plist package_firmware.json \
  > "$work/source.tar"
mkdir -p "$work/build/tft-qemu/downloads"
tar -xOf "$work/source.tar" TFTEmulator/sources.txt > "$work/sources.txt"
while read -r checksum archive directory url; do
  printf '%s  %s\n' "$checksum" "$downloads/$archive" | shasum -a 256 -c - >&2
  cp "$downloads/$archive" "$work/build/tft-qemu/downloads/$archive"
done < "$work/sources.txt"
COPYFILE_DISABLE=1 tar -rf "$work/source.tar" -C "$work" build/tft-qemu/downloads
gzip -1c "$work/source.tar" > "$output"
printf 'Created iOS source bundle: %s\n' "$output"
