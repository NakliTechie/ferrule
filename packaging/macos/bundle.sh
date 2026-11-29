#!/usr/bin/env bash
# Assemble dist/Ferrule.app around a built binary, and sign it when an identity is given.
#
#   packaging/macos/bundle.sh <binary> <version> [signing-identity]
#
# Called by `make bundle` and `make app-dist`. It lives in a script rather than in the
# Makefile because app-dist used to call `$(MAKE) bundle` inside a recipe, and `make -n`
# runs such a line for real instead of printing it — a dry run that builds, and in a
# release recipe, a dry run that could upload.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

BIN="${1:?usage: bundle.sh <binary> <version> [identity]}"
VERSION="${2:?usage: bundle.sh <binary> <version> [identity]}"
IDENTITY="${3:-}"
APP="dist/Ferrule.app"

test -x "$BIN" || { echo "bundle: $BIN is not an executable" >&2; exit 1; }

# Only ever remove a Ferrule.app this script is about to rebuild.
case "$APP" in
  */Ferrule.app) rm -rf -- "$APP" ;;
  *) echo "bundle: refused cleanup of unexpected path: $APP" >&2; exit 1 ;;
esac

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
sed "s/__VERSION__/${VERSION}/g" packaging/Info.plist > "$APP/Contents/Info.plist"
cp packaging/Ferrule.icns "$APP/Contents/Resources/Ferrule.icns"
cp "$BIN" "$APP/Contents/MacOS/Ferrule"
chmod +x "$APP/Contents/MacOS/Ferrule"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# Extended attributes become ._ sidecar files in a zip, which is litter in a download and
# noise for anyone unpacking it on Linux. Clear them before signing: a signature covers
# the bundle as it stands, so clearing afterwards would break it.
xattr -cr "$APP" 2>/dev/null || true

if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" \
    --timestamp --options runtime \
    --entitlements packaging/macos/entitlements.plist \
    "$APP"
  codesign --verify --strict --verbose=2 "$APP"
  echo "bundle: signed as $IDENTITY"
else
  echo "bundle: unsigned (ad-hoc); pass an identity to sign"
fi
