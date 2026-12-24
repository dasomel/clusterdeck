#!/usr/bin/env bash
# Release gate: the tag must match the workspace version (the single source; scripts/build-app.sh
# writes it into Info.plist), Cargo.lock and CHANGELOG.md must agree with it.
# Usage: scripts/check-release-version.sh vX.Y.Z
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:?usage: $0 vX.Y.Z}"
VERSION="$(awk '/^\[workspace.package\]/{f=1;next} f&&/^version *=/{gsub(/"/,"",$3);print $3;exit}' "$ROOT/Cargo.toml")"
[[ -n "$VERSION" ]] || { echo "could not read workspace version from Cargo.toml" >&2; exit 1; }
[[ "$TAG" == "v$VERSION" ]] || { echo "tag $TAG does not match workspace version $VERSION (expected v$VERSION)" >&2; exit 1; }
for crate in clusterdeck-core clusterdeck-ffi; do
  locked="$(awk -v n="\"$crate\"" '$1=="name"{f=($3==n);next} f&&$1=="version"{gsub(/"/,"",$3);print $3;exit}' "$ROOT/Cargo.lock")"
  [[ "$locked" == "$VERSION" ]] || { echo "Cargo.lock has $crate $locked, expected $VERSION" >&2; exit 1; }
done
grep -qE "^## \[${VERSION//./\\.}\]" "$ROOT/CHANGELOG.md" || { echo "CHANGELOG.md has no '## [$VERSION]' section" >&2; exit 1; }
echo "version ok: $TAG"
