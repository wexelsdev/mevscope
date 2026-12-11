#!/bin/sh
# Downloads the Luau sources mevscope needs into Sources/Luau: the VM and compiler, plus
# whatever other Luau components they include (found automatically, since Luau moves code
# between folders across versions).
# Run once from the package root:   sh scripts/fetch-luau.sh
# Pin a version:                    LUAU_TAG=0.749 sh scripts/fetch-luau.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST="$ROOT/Sources/Luau"
REPO=https://github.com/luau-lang/luau.git

if [ -z "${LUAU_TAG:-}" ]; then
    # Highest numeric release tag (Luau tags look like 0.749).
    LUAU_TAG=$(git ls-remote --tags --refs "$REPO" \
        | sed 's#.*refs/tags/##' | grep -E '^[0-9]+\.[0-9]+$' | sort -t. -k1,1n -k2,2n | tail -1)
fi
echo "Luau $LUAU_TAG"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$LUAU_TAG" "$REPO" "$TMP/luau"
cd "$TMP/luau"

# Start from what mevscope uses directly, then add every component whose headers they include.
PARTS="Common Ast Compiler VM"
while :; do
    added=""
    for h in $(for p in $PARTS; do grep -rhoE '#include "Luau/[A-Za-z0-9_]+\.h"' "$p" 2>/dev/null || true; done \
               | sed 's/#include "//; s/"$//' | sort -u); do
        have=""
        for p in $PARTS; do [ -f "$p/include/$h" ] && have=1; done
        [ -n "$have" ] && continue
        owner=$(ls -d */include/"$h" 2>/dev/null | head -1 | cut -d/ -f1 || true)
        if [ -z "$owner" ]; then
            echo "warning: $h not found in the Luau sources"
            continue
        fi
        case " $PARTS " in
            *" $owner "*) ;;
            *) PARTS="$PARTS $owner"; added=1; echo "  + $owner (for $h)" ;;
        esac
    done
    [ -z "$added" ] && break
done
echo "components: $PARTS"

# Replace previously vendored components (keep our own include/ and shim/).
for old in "$DEST"/*/; do
    name=$(basename "$old")
    case "$name" in include|shim) ;; *) rm -rf "$old" ;; esac
done
for part in $PARTS; do
    mkdir -p "$DEST/$part"
    for sub in include src; do
        [ -d "$part/$sub" ] && cp -R "$part/$sub" "$DEST/$part/$sub"
    done
done
cp LICENSE.txt "$DEST/LICENSE.txt"
echo "$LUAU_TAG" > "$DEST/VERSION"
echo "done: $DEST"
