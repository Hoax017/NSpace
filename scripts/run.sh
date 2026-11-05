#!/usr/bin/env bash
# Build and launch NSpace; `./scripts/run.sh install` copies to /Applications and registers with LaunchServices
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh release

if [ "${1:-}" = "install" ]; then
  # Copy first, swap after: a failed copy must leave the installed app in place.
  NEW=/Applications/.NSpace.app.new
  OLD=/Applications/.NSpace.app.old
  rm -rf "$NEW" "$OLD"
  trap 'rm -rf "$NEW"' EXIT
  cp -R build/NSpace.app "$NEW"
  [ ! -e /Applications/NSpace.app ] || mv /Applications/NSpace.app "$OLD"
  mv "$NEW" /Applications/NSpace.app
  rm -rf "$OLD"
  LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  "$LSREG" -f /Applications/NSpace.app
  echo "✓ Installed /Applications/NSpace.app and registered with LaunchServices"
  open /Applications/NSpace.app
else
  open build/NSpace.app
fi
