#!/bin/zsh
# Builds the app into ./build. Usage: Scripts/build.sh [debug|release] [--install] [--run]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="release"
INSTALL=0
RUN=0
for arg in "$@"; do
  case "$arg" in
    debug|release) CONFIG="$arg" ;;
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
  esac
done

source "$ROOT/Scripts/identity.sh"
echo "▸ swift build ($CONFIG)"
swift build -c "$CONFIG" --package-path "$ROOT"
BIN_DIR="$(swift build -c "$CONFIG" --package-path "$ROOT" --show-bin-path)"
APP="$ROOT/build/$APP_NAME.app"

rm -rf "$APP"
assemble_bundle "$APP" "$BIN_DIR"

# A stable Apple Development identity when there is one, so macOS sees the same app after every rebuild.
IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' | sed -E 's/.*"(.*)"/\1/' || true)"
fi
if [ -n "$IDENTITY" ]; then
  echo "▸ codesign with: $IDENTITY"
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
else
  echo "▸ codesign ad-hoc"
  codesign --force --sign - "$APP"
fi
echo "✓ Built $APP"

if [ "$INSTALL" = "1" ]; then
  echo "▸ Installing to /Applications"
  pkill -x "$EXECUTABLE" 2>/dev/null || true
  rm -rf "/Applications/$APP_NAME.app"
  cp -R "$APP" "/Applications/$APP_NAME.app"
  APP="/Applications/$APP_NAME.app"
fi

if [ "$RUN" = "1" ]; then
  pkill -x "$EXECUTABLE" 2>/dev/null || true
  sleep 0.3
  open "$APP"
  echo "✓ Launched"
fi
