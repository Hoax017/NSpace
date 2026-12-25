#!/usr/bin/env bash
# Performance suite: opens folders of 10,000 and 50,000 files in the real window and measures time, freezes, memory and idle CPU.
# Takes one to two minutes after the build. Use a quiet Mac, leave NSpace in front, and expect a window. Report: build/perf/report.txt
#
# It measures an optimized build with the self-test inside, as an app with an id of its own, so that neither the settings nor the
# file handlers of the installed NSpace are involved.
set -euo pipefail
cd "$(dirname "$0")/.."
if running=$(pgrep -x NSpace); then
  echo "NSpace is running (pid $(echo $running)). Quit it, then run perf.sh again." >&2
  exit 2
fi
ID=com.nspace.NSpace.perf
OUT="$PWD/build/perf"
APP="$OUT/NSpace Performance.app"
swift build -c release --product NSpace --scratch-path .build/perf -Xswiftc -DDEBUG

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/perf/release/NSpace "$APP/Contents/MacOS/NSpace"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/*.lproj "$APP/Contents/Resources/"
plutil -replace CFBundleIdentifier -string "$ID" "$APP/Contents/Info.plist"
# It must not offer itself for folders, links or services
for KEY in CFBundleDocumentTypes CFBundleURLTypes NSServices; do
  plutil -remove "$KEY" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
done
codesign --force --sign - --identifier "$ID" "$APP" 2>/dev/null

ROOT="$(mktemp -d)"
# `defaults delete` leaves an empty file behind
trap 'rm -rf "$ROOT"; defaults delete "$ID" >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/$ID.plist"' EXIT
python3 -I - "$ROOT" <<'PY'
import os, sys
kinds = ["txt", "jpg", "pdf", "swift", "zip", "mov", "md", "json"]
for folder, count in [("small", 20), ("large", 10_000), ("huge", 50_000), ("other", 500)]:
    path = os.path.join(sys.argv[1], folder)
    os.mkdir(path)
    for i in range(count):
        name = os.path.join(path, f"{'Report Photo Note Draft'.split()[i % 4]} {i * 7919 % count}")
        if i % 25 == 0:
            os.mkdir(name)
            continue
        with open(f"{name}.{kinds[i % 8]}", "wb") as f:
            f.write(b"x" * (i % 300))
PY

CODE=0
NSPACE_UITEST=1 NSPACE_UITEST_OUT="$OUT" NSPACE_PERF_ROOT="$ROOT" "$APP/Contents/MacOS/NSpace" >"$OUT/log.txt" 2>&1 || CODE=$?
cat "$OUT/report.txt" 2>/dev/null || { echo "(no report, see $OUT/log.txt)"; CODE=1; }
exit "$CODE"
