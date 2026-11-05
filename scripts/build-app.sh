#!/usr/bin/env bash
# NSpace build pipeline without Xcode: swift build → assemble .app → sign
# Usage: ./scripts/build-app.sh [debug|release]   (default release)
# Signing identity priority: env SIGN_IDENTITY > the local fixed certificate "NSpace Dev" (I-29 root fix: ad-hoc changes the fingerprint on every build,
# so the icon service/TCC treats each build as an unknown app: blank icons + FDA grant drift) > ad-hoc fallback (CI without a certificate lands here automatically)
if [ -z "${SIGN_IDENTITY:-}" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "NSpace Dev"; then
  SIGN_IDENTITY="NSpace Dev"
fi
# Environment: SIGN_IDENTITY can point to a self-signed certificate so TCC grants persist across builds; default "-" (ad-hoc)
set -euo pipefail
cd "$(dirname "$0")/.."

CONF="${1:-release}"
APP="build/NSpace.app"
BIN=".build/$CONF/NSpace"

swift build -c "$CONF"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/NSpace"

# The probe stays out of the bundle (production binary isolation)
cp Support/Info.plist "$APP/Contents/Info.plist"
VERSION="$(cat VERSION | tr -d '[:space:]')"
BUILD_NUM="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUM" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Localization and icons
cp -R Resources/en.lproj "$APP/Contents/Resources/"
if [ ! -f Support/NSpace.icns ]; then
  swift scripts/generate-icon.swift Support/icon_1024.png
  ./scripts/make-icns.sh
fi
cp Support/NSpace.icns "$APP/Contents/Resources/NSpace.icns"

codesign --force --sign "${SIGN_IDENTITY:--}" --identifier com.nspace.NSpace "$APP"
echo "✓ Built and signed $APP (v$VERSION build $BUILD_NUM, sign=${SIGN_IDENTITY:-ad-hoc})"

# LS registration hygiene (I-15 root-cause regression guard): remove com.nspace registrations for vanished paths (leftovers from concurrent worktree builds
# make LaunchServices resolve to a dead bundle → setting the default app fails with "could not open the file" and the TCC panel loses the icon), then register the current build.
# CI runners have no existing registration (zero grep hits would kill the script under pipefail: item 5 on this project's pitfall list, confirmed by a CI recurrence),
# and registration means nothing for CI artifacts, so this runs only in a local dev environment.
if [ -z "${CI:-}" ]; then
  LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  # A dump line reads "path:   /some dir/NSpace.app (0x1a2b)": keep the whole path, spaces included.
  { "$LSREG" -dump 2>/dev/null | grep -E "^path:" | grep -i nspace | sed -E 's/^path:[[:space:]]+//; s/ \(0x[0-9a-f]+\)$//' | sort -u || true; } | while IFS= read -r p; do
    [ -d "$p" ] || "$LSREG" -u "$p" >/dev/null 2>&1 || true
  done
  "$LSREG" -f "$APP" >/dev/null 2>&1 || true
  echo "✓ LaunchServices cleared dead registrations and registered $APP"
fi
