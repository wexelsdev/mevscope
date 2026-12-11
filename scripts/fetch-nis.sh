#!/bin/sh
# Downloads NVIDIA Image Scaling (NIS, MIT licence) shader sources into third_party/nis,
# so they can be ported to Metal for `-F nis`.
# Run once from the package root:   sh scripts/fetch-nis.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST="$ROOT/third_party/nis"
REPO=https://github.com/NVIDIAGameWorks/NVIDIAImageScaling.git

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
git -c advice.detachedHead=false clone --quiet --depth 1 "$REPO" "$TMP/nis"

mkdir -p "$DEST"
cp "$TMP/nis/NIS/"*.h "$DEST/" 2>/dev/null || true
cp "$TMP/nis/NIS/"*.hlsl "$DEST/" 2>/dev/null || true
cp "$TMP/nis/NIS/"*.glsl "$DEST/" 2>/dev/null || true
for f in LICENSE LICENSE.txt license.txt; do
    [ -f "$TMP/nis/$f" ] && cp "$TMP/nis/$f" "$DEST/LICENSE.txt" && break
done
(cd "$TMP/nis" && git rev-parse HEAD) > "$DEST/VERSION"
echo "files:"
ls -la "$DEST"
echo "done: $DEST"
