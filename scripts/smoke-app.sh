#!/usr/bin/env bash
# Release smoke check: the bundled binary must answer --dns-responder-selftest (no UI, no side
# effects) and its Info.plist must carry the workspace version (numeric base in the Apple keys).
# Usage: scripts/smoke-app.sh <ClusterDeck.app> <arm64|x86_64> <version>
set -euo pipefail
APP="${1:?app path}"; ARCH="${2:?arch}"; VERSION="${3:?version}"
TOKEN="clusterdeck-dns-responder-ok v1" # SELFTEST_TOKEN in crates/clusterdeck-core responder.rs
BIN="$APP/Contents/MacOS/ClusterDeckApp"
[[ -x "$BIN" ]] || { echo "missing executable $BIN" >&2; exit 1; }

plist_version="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"
[[ "$plist_version" == "${VERSION%%-*}" ]] || { echo "Info.plist version $plist_version, expected ${VERSION%%-*}" >&2; exit 1; }
full_version="$(plutil -extract ClusterDeckVersion raw "$APP/Contents/Info.plist")"
[[ "$full_version" == "$VERSION" ]] || { echo "ClusterDeckVersion $full_version, expected $VERSION" >&2; exit 1; }

if ! arch "-$ARCH" /usr/bin/true 2>/dev/null; then
  echo "SKIPPED selftest: this runner cannot execute $ARCH binaries (no Rosetta); $BIN was not launched"
  exit 0
fi
# perl's alarm survives exec: a binary that starts the GUI instead of exiting fails, not hangs.
out="$(perl -e 'alarm 60; exec @ARGV or die "exec failed: $!\n"' arch "-$ARCH" "$BIN" --dns-responder-selftest)" ||
  { echo "selftest failed (exit $?) for $ARCH" >&2; exit 1; }
[[ "$out" == "$TOKEN" ]] || { echo "selftest printed '$out', expected '$TOKEN'" >&2; exit 1; }
echo "smoke ok: $ARCH $VERSION"
