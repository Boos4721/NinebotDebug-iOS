#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_PATH="${1:-$ROOT_DIR/dist/NinebotDebug-iOS-unsigned.ipa}"
if [[ "$OUTPUT_PATH" != /* ]]; then
  OUTPUT_PATH="$ROOT_DIR/$OUTPUT_PATH"
fi
mkdir -p "$(dirname -- "$OUTPUT_PATH")"

TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ninebot-ipa.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT

xcodebuild \
  -project "$ROOT_DIR/NinebotDebug.xcodeproj" \
  -scheme NinebotDebug \
  -destination 'generic/platform=iOS' \
  -configuration Release \
  -derivedDataPath "$TEMP_DIR/DerivedData" \
  CODE_SIGNING_ALLOWED=NO \
  build

APP_PATH="$TEMP_DIR/Payload/NinebotDebug.app"
mkdir -p "$TEMP_DIR/Payload"
ditto "$TEMP_DIR/DerivedData/Build/Products/Release-iphoneos/NinebotDebug.app" "$APP_PATH"
xattr -cr "$APP_PATH"
test "$(xcrun lipo -archs "$APP_PATH/NinebotDebug")" = arm64
# Xcode strips headers during embedding but skips CodeSignOnCopy for unsigned builds.
for name in NinebotTFTQEMU NinebotTFTJIT; do
  framework="$APP_PATH/Frameworks/$name.framework"
  test -s "$framework/Notices.txt"
  test "$(xcrun lipo -archs "$framework/$name")" = arm64
  codesign --force --sign - --timestamp=none "$framework"
  codesign --verify --strict "$framework"
done
python3 - "$TEMP_DIR" "$OUTPUT_PATH" <<'PY'
import os
import pathlib
import stat
import sys
import zipfile

root = pathlib.Path(sys.argv[1])
output = pathlib.Path(sys.argv[2])
payload = root / "Payload"
firmware_paths = [path for path in payload.rglob("*")
                  if path.suffix.lower() == ".bin" or path.name == "FirmwareAssets"]
if firmware_paths:
    raise SystemExit("Firmware must be distributed as Release assets, not inside the IPA")
with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_STORED, allowZip64=True) as archive:
    for current, directories, files in os.walk(payload, followlinks=False):
        current_path = pathlib.Path(current)
        for name in list(directories):
            path = current_path / name
            if path.is_symlink():
                directories.remove(name)
                entries = [(path, True)]
            else:
                entries = []
            for entry, is_link in entries:
                relative = entry.relative_to(root).as_posix()
                info = zipfile.ZipInfo(relative)
                info.create_system = 3
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, os.readlink(entry).encode())
        for name in files:
            path = current_path / name
            if name.startswith("._") or path.name == ".DS_Store":
                continue
            relative = path.relative_to(root).as_posix()
            info = zipfile.ZipInfo(relative)
            info.create_system = 3
            if path.is_symlink():
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, os.readlink(path).encode())
            else:
                info.external_attr = (stat.S_IFREG | (path.stat().st_mode & 0o777)) << 16
                archive.writestr(info, path.read_bytes())
PY

unzip -Z1 "$OUTPUT_PATH" | awk '$0 == "Payload/NinebotDebug.app/Info.plist" { found = 1 } END { exit !found }'
printf 'Created unsigned re-signable IPA: %s\n' "$OUTPUT_PATH"
