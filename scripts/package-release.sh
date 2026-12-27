#!/usr/bin/env zsh
set -euo pipefail

if [ $# -lt 3 ]; then
  echo "Usage: $0 <path-to-Folded Cloud.app> <version> <output-dir>"
  exit 1
fi

APP_PATH="$1"
VERSION="$2"
OUT_DIR="$3"

if [ ! -d "$APP_PATH" ]; then
  echo "Error: App bundle not found at: $APP_PATH" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
ZIP_NAME="FoldedCloud-${VERSION}-macos-arm64.zip"
DMG_NAME="FoldedCloud-${VERSION}-macos-arm64.dmg"
ZIP_PATH="${OUT_DIR}/${ZIP_NAME}"
DMG_PATH="${OUT_DIR}/${DMG_NAME}"

echo "==> Creating auto-update archive: ${ZIP_PATH}"
rm -f "$ZIP_PATH"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "==> Creating macOS installer DMG: ${DMG_PATH}"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP_PATH" "${STAGE_DIR}/Folded Cloud.app"
ln -s /Applications "${STAGE_DIR}/Applications"
touch "${STAGE_DIR}/.metadata_never_index"

DMG_CREATED=0
for attempt in 1 2 3 4 5; do
  rm -f "$DMG_PATH"
  if /usr/bin/hdiutil create \
    -volname "Folded Cloud ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -fs HFS+ \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"; then
    DMG_CREATED=1
    break
  fi
  echo "Warning: hdiutil create failed on attempt ${attempt}/5 (Resource busy); retrying..." >&2
  sleep $((attempt * 3))
done

if [ "$DMG_CREATED" -ne 1 ]; then
  echo "Error: hdiutil create failed after 5 attempts" >&2
  exit 1
fi

echo "==> Generating SHA256SUMS.txt"
(
  cd "$OUT_DIR"
  /usr/bin/shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

echo "==> Packaged release artifacts:"
ls -lh "$OUT_DIR"
cat "${OUT_DIR}/SHA256SUMS.txt"

