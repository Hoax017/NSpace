#!/usr/bin/env bash
# NSpace project-local enforcement: the Swift-stack instance of the pod four axioms (replaces META's Go reference pod-lint.sh).
# Also machine-checks BG-1, no writes to authoritative state from the presentation layer. Runs on pre-commit; violations exit 1.
set -uo pipefail
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
PODS="$ROOT/Sources/Pods"
APP="$ROOT/Sources/NSpaceApp"
rc=0

# ---- Pod four axioms (Swift adaptation, deviations registered in META_COMPLIANCE.json) ----
if [ -d "$PODS" ]; then
  for pod in "$PODS"/*/; do
    [ -d "$pod" ] || continue
    name="$(basename "$pod")"

    # Axiom 3: single external contract surface
    [ -f "$pod/Contract.swift" ] || { echo "✗ [$name] missing Contract.swift (Axiom 3: expose only a unified contract)"; rc=1; }

    # Axiom 4: self-contained physical proof (SwiftPM forces a separate Tests/ directory; equivalent enforcement: a same-named non-empty test directory)
    tests="$ROOT/Tests/${name}Tests"
    if [ ! -d "$tests" ] || [ -z "$(find "$tests" -name '*.swift' -print -quit 2>/dev/null)" ]; then
      echo "✗ [$name] missing non-empty Tests/${name}Tests/ (Axiom 4: independent self-contained physical proof)"; rc=1
    fi

    # Axiom 2: zero global mutable state (UserDefaults.standard / home-made global singletons; FileManager is the controlled plant, not banned)
    hits="$(grep -rnE 'UserDefaults\.standard|static (var|let) shared' "$pod" 2>/dev/null | grep -vE ':[0-9]+:\s*//')"
    if [ -n "$hits" ]; then
      echo "✗ [$name] global singleton/UserDefaults.standard (Axiom 2: constructor injection):"; echo "$hits" | sed 's/^/      /'; rc=1
    fi

    # BG-11: zero intrusion: pods must never import other pods (shared dependencies only compose through the Kernel contract layer)
    others="$(ls "$PODS" | grep -v "^$name\$" | paste -sd'|' -)"
    if [ -n "$others" ]; then
      xhits="$(grep -rnE "^\s*import ($others)\b" "$pod" 2>/dev/null)"
      if [ -n "$xhits" ]; then
        echo "✗ [$name] cross-pod import (BG-11: zero intrusion):"; echo "$xhits" | sed 's/^/      /'; rc=1
      fi
    fi
  done
fi

# ---- BG-1: presentation layer must not write authoritative state (no write-type FileManager APIs or direct JSON saves in NSpaceApp) ----
if [ -d "$APP" ]; then
  # UISelfTest.swift is exempt: the UI self-test channel (gated by the NSPACE_UITEST env var, not a product path) needs to
  # create/delete temp fixture files; it is a test harness, like Tests/, and is not the presentation layer writing authoritative state
  whits="$(grep -rnE 'FileManager\.[a-zA-Z]*\.(copyItem|moveItem|removeItem|trashItem|createDirectory|createFile)|copyfile\(' "$APP" 2>/dev/null | grep -v 'UISelfTest.swift' | grep -vE ':[0-9]+:\s*//')"
  if [ -n "$whits" ]; then
    echo "✗ [NSpaceApp] presentation layer calls a write-type file API directly (BG-1, must go through an OperationSpec Command):"
    echo "$whits" | sed 's/^/      /'; rc=1
  fi
fi

# ---- Locations (V2f): a path on a server must never become a path on this Mac ----
# displayPath, displayName, overlapKey and .display are for the screen and for comparing. A file URL built from one names
# whatever this Mac has at the same path. localURL is the only way to a path, and it is nil on a server, so never forced.
# RemoteName.value is allowed: it is one checked name, and working copies are stored under it.
if [ -d "$ROOT/Sources" ]; then
  shown='(displayPath|overlapKey|display|displayName)([^A-Za-z0-9_(]|$)'
  lhits="$(grep -rnE --include='*.swift' "(fileURLWithPath|filePath|atPath|toPath|appendingPathComponent|appending\((path|component)).*\.$shown|localURL!" "$ROOT/Sources" 2>/dev/null | grep -vE ':[0-9]+:[[:space:]]*(//|\*)')"
  if [ -n "$lhits" ]; then
    echo "✗ [Locations] a path built from text for the screen, or a forced localURL (use FileLocation.localURL and handle nil):"
    echo "$lhits" | sed 's/^/      /'; rc=1
  fi
fi

# ---- Network (P3): one checked way out for http, and one for a socket ----
# The app has an App Transport Security exception, so NSpace itself decides about http, unknown certificates and redirects.
# That happens in NSpaceWeb/CheckedSession.swift. A URLSession, connection or redirect made anywhere else would skip it.
if [ -d "$ROOT/Sources" ]; then
  door="$ROOT/Sources/NSpaceWeb/CheckedSession.swift"
  open='URLSession(\.init)?[[:space:]]*\(|URLSession\.(shared|self)|:[[:space:]]*URLSession[?!]?[[:space:]]*=|NSURLConnection|NWConnection|NWBrowser|import Network([^A-Za-z]|$)|willPerformHTTPRedirection|\.useCredential|getStreamsToHost|CFStreamCreatePairWithSocketToHost|CFReadStreamCreateForHTTP|WKWebView'
  nhits="$(grep -rnE --include='*.swift' "$open" "$ROOT/Sources" 2>/dev/null | grep -vF "$door:" | grep -vE ':[0-9]+:[[:space:]]*(//|\*)')"
  if [ -n "$nhits" ]; then
    echo "✗ [Network] a way out that skips the checks (use NSpaceWeb):"
    echo "$nhits" | sed 's/^/      /'; rc=1
  fi
  for rule in 'server\.host(of: url)' 'LocalNetwork\.way(to:' 'trust\.allowsClearText(' 'trust\.isTrusted(' 'tlsMinimumSupportedProtocolVersion = \.TLSv12'; do
    if [ -f "$door" ] && ! grep -vE '^[[:space:]]*//' "$door" | grep -q "$rule"; then
      echo "✗ [Network] CheckedSession.swift no longer has: $rule"; rc=1
    fi
  done
  # FTP is no HTTP, and URLSession does not speak it with encryption that begins in mid-connection (design note, 4.4). Its one way
  # out is NSpaceWeb/CheckedChannel.swift, under the same rules. A socket, or TLS by hand, made anywhere else would skip them.
  channel="$ROOT/Sources/NSpaceWeb/CheckedChannel.swift"
  raw='(^|[^A-Za-z_.])socket[[:space:]]*\(|Darwin\.(socket|connect)[[:space:]]*\(|SSLCreateContext|SSLHandshake|CFSocketCreate|CFSocketConnect|CFStreamCreatePair'
  shits="$(grep -rnE --include='*.swift' "$raw" "$ROOT/Sources" 2>/dev/null | grep -vF "$channel:" | grep -vE ':[0-9]+:[[:space:]]*(//|\*)')"
  if [ -n "$shits" ]; then
    echo "✗ [Network] a socket that skips the checks (use CheckedChannel of NSpaceWeb):"
    echo "$shits" | sed 's/^/      /'; rc=1
  fi
  # Without -q, which ends the pipe early and makes pipefail see an error
  for rule in 'LocalNetwork\.way(to:' 'trust\.allowsClearText(' 'trust\.isTrusted(' 'SSLSetProtocolVersionMin(context, \.tlsProtocol12)' '\.breakOnServerAuth' 'throw WireFailure\.clearText'; do
    if [ -f "$channel" ] && ! grep -vE '^[[:space:]]*//' "$channel" | grep "$rule" >/dev/null; then
      echo "✗ [Network] CheckedChannel.swift no longer has: $rule"; rc=1
    fi
  done
fi

# ---- Pinpoint invariants (SearchEngine, surfaced by a real red in v0.19.17) ----
# Pure-function unit tests can prove "the formula is right", not "the call site really uses it": remove the formula from drainSpotlight and
# SearchEngineTests still goes 11/11 green (adversarial review measured 3/3). These greps fill that hole.
# Note comment lines must be stripped before grepping: the first version did not, and with the autoreleasepool in the code deleted
# the comment above it, "one autoreleasepool per directory", still matched, so the gate might as well not exist.
codeonly() { grep -vE '^\s*(//|///|\*)' "$1" 2>/dev/null; }
SESS="$ROOT/Sources/Pods/SearchEngine/InternalSession.swift"
WALK="$ROOT/Sources/Pods/SearchEngine/LevelOrderWalk.swift"
if [ -f "$SESS" ] && [ -f "$WALK" ]; then
  if ! codeonly "$SESS" | grep -q 'SearchLimits\.spotlightReadBudget(kept:'; then
    echo "✗ [SearchEngine] read budget not computed through SearchLimits.spotlightReadBudget"
    echo "      (channel A eats maxResults in one go → append() teardown → channel B silently starves)"
    rc=1
  fi
  if codeonly "$SESS" | grep -qE 'readBudget = max\(0, SearchLimits\.maxResults'; then
    echo "✗ [SearchEngine] bypasses the channel B reservation, computing the read budget directly from maxResults"
    rc=1
  fi
  if ! codeonly "$SESS" | grep -q 'LevelOrderWalk\.walk(root:'; then
    echo "✗ [SearchEngine] scan() does not use LevelOrderWalk (back to DFS: shallow hits found 15s late)"
    rc=1
  fi
  if ! codeonly "$WALK" | grep -q 'autoreleasepool {'; then
    echo "✗ [SearchEngine] LevelOrderWalk lacks autoreleasepool (peak RSS 51MB → 1219MB, measured on a real machine)"
    rc=1
  fi
fi

[ $rc -eq 0 ] && echo "pod-lint-swift: all pods and presentation layer passed ✓"
exit $rc
