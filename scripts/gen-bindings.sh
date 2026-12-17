#!/usr/bin/env bash
# Builds the Rust FFI static library and regenerates the UniFFI Swift bindings.
# Usage: scripts/gen-bindings.sh [--target aarch64-apple-darwin|x86_64-apple-darwin] [--debug]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG="$ROOT/macos/ClusterDeckApp"
PROFILE=release; PROFILE_FLAG="--release"; TARGET_ARGS=(); TARGET_DIR="$ROOT/target"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET_ARGS=(--target "$2"); TARGET_DIR="$ROOT/target/$2"; shift 2 ;;
    --debug) PROFILE=debug; PROFILE_FLAG=""; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
LIB="$TARGET_DIR/$PROFILE/libclusterdeck_ffi.a"
cargo build --manifest-path "$ROOT/Cargo.toml" -p clusterdeck-ffi $PROFILE_FLAG ${TARGET_ARGS[@]+"${TARGET_ARGS[@]}"}
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cargo run -q --manifest-path "$ROOT/Cargo.toml" -p clusterdeck-ffi --features bindgen --bin uniffi-bindgen -- \
  generate --library "$LIB" --language swift --out-dir "$TMP"
mkdir -p "$PKG/Sources/ClusterDeckApp/Generated" "$PKG/Sources/ClusterDeckFFIFFI/include"
cp "$TMP/ClusterDeckFFI.swift" "$PKG/Sources/ClusterDeckApp/Generated/ClusterDeckFFI.swift"
cp "$TMP/ClusterDeckFFIFFI.h" "$PKG/Sources/ClusterDeckFFIFFI/include/ClusterDeckFFIFFI.h"
echo "bindings ok -> $PKG ($LIB)"
