#!/bin/zsh
# Retakes the pictures in docs/ from made-up data: a fake S3 server inside the app, filled with files that never
# existed. Nothing of anyone's own is in them, and nothing is shown on screen while they are taken.
# Build first (Scripts/build.sh release). Usage: Scripts/screenshots.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Dots3.app/Contents/MacOS/Dots3"
[ -x "$APP" ] || { echo "Build the app first: Scripts/build.sh release" >&2; exit 1; }
mkdir -p "$ROOT/docs"

# shot <file name> <demo> [VAR=value ...]
shot() {
  local name="$1" demo="$2"; shift 2
  local scratch="$(mktemp -d)"
  env DOTS3_HOME="$scratch" DOTS3_SCALE=2 DOTS3_DEMO="$demo" DOTS3_CAPTURE="$ROOT/docs/$name.png" "$@" "$APP" \
    | grep -q CAPTURE || { rm -rf "$scratch"; echo "✗ $name" >&2; exit 1; }
  rm -rf "$scratch"
  echo "✓ docs/$name.png"
}

shot browse browse
shot connection welcome
shot transfers transfers
shot share share
shot delete delete
shot scoped scoped
